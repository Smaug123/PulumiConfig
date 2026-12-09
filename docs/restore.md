# Restoring a server from its backup

How to build a server on a new droplet and put the newest backup's data on it. The same steps serve three purposes:

- **A rehearsal:** check that the backup restores, on a throwaway droplet, without touching the running server.
- **A replacement:** move the running server onto a new droplet, keeping the old one as a fallback until the new one has proved itself.
- **A disaster:** the server is gone, and the backup is all that's left.

The backup holds the data of the services listed under `services.backups.sources` (see `PulumiWebServer/Nix/backups/backups.nix`).
Everything else comes from the configuration, or starts afresh: the website, certificates, Prometheus's metrics and Grafana's state.

## What you need

- A shell in this repository's dev shell (`nix develop`), with `doctl` signed in (`doctl auth init`).
- A build host, as for `deploy.sh`. It needs SSH access, must build for the server's architectures, and your Nix store must trust its signatures. `provision.py install` builds there, and has no fallback to building locally. Choose one with `--build-host` or `BUILD_HOST`.
- The server's own flake (see `deploy.sh`), called `FLAKE` below.
- The secrets. They hold the backup repository's address and password, so without them the backup can't be read. You need one of these:
  - the running server's `/etc/secrets.json.age`, with the age key it's encrypted to (by default `~/.age/secrets-key.txt`);
  - the plaintext secrets JSON, kept somewhere other than the server, such as a password manager.
- For a replacement or a disaster, a Cloudflare API token for `dns-sync` (see `dns-sync/dns_sync.py`).

## Why the steps are as they are

- **Restore a snapshot by its ID.** `restore-backup` with no argument restores the newest snapshot from a host with this machine's hostname. A rehearsal has its own hostname, so it would find nothing.
- **The new machine mustn't back up before it's restored.** Its backup would go into the real repository: from a rehearsal, as noise; from a new server, as a snapshot of empty data under the server's hostname. So its configuration doesn't start the backup timer.
- **A new machine doesn't ask Let's Encrypt for real certificates until DNS points at it.** Before then every attempt fails, and repeated failures hit Let's Encrypt's rate limits. So its configuration uses staging certificates until it goes live.
- **A rehearsal mustn't act on the world.** It has the real server's data and credentials. Its configuration therefore keeps these from starting:
  - Syncthing, which would sync with your real devices under the server's identity;
  - Gitea's mirrors, which could push the snapshot's older state over newer commits elsewhere;
  - Woodpecker's agent, which could run scheduled pipelines with the real secrets.
- **Systemd masks don't fence anything here.** `systemctl mask --runtime` puts its mask in `/run/systemd/system`. NixOS installs units in `/etc/systemd/system`, which takes precedence. So the fences are in the configuration.
- **The restore starts again only the units which were running before it.** A unit which never started, or which had failed, stays stopped, so check every unit afterwards.
- **A restore which stopped partway is different.** If `restore-backup` fails after it has begun replacing data, running it again starts every unit it covers, including Syncthing. In a rehearsal, don't run it again: delete the droplet and start afresh.
- **Only one server may run Syncthing with the server's identity, or back up under its hostname.** In a replacement, the old server's services stop before the restore, and it's powered off once the new one is live. Before you ever power the old one on again, power off the new one.

In the commands below, replace the capitalised placeholders:
- `NEW` is the new droplet's name, and the name of its configuration in `FLAKE`;
- `IP` is the new droplet's public IPv4 address;
- `OLD` is how you SSH to the running server as a user with sudo, by its address, such as `admin@203.0.113.7`;
- `DOMAIN` is the server's domain, and `GITEA_HOST` is Gitea's, such as `gitea.example.com`;
- `UNITS` are the units which the backup covers (step 4 lists them).

## 1. Give the new droplet a configuration

In `FLAKE`, add `nixosConfigurations.NEW`.
It is the server's configuration with three changes:
- the disk layout of `nixosModules.digitalocean-disk`;
- networking from `NEW/droplet.json`;
- the fences above.

`PulumiWebServer/Nix/example/configuration.nix` shows the disk and networking parts. Keep whatever else `default` has, apart from its hardware and networking:

```nix
# in FLAKE's flake.nix, beside nixosConfigurations.default
nixosConfigurations.NEW = nixpkgs.lib.nixosSystem {
  inherit system;
  modules = [
    infra.nixosModules.default
    infra.nixosModules.digitalocean-disk
    ./configuration.nix
    ./NEW/configuration.nix
  ];
};
```

```nix
# FLAKE/NEW/configuration.nix
{config, lib, ...}: let
  droplet = config.services.digitalocean-networking.droplet;
in {
  services.digitalocean-networking.enable = true;
  services.digitalocean-networking.droplet = lib.importJSON ./droplet.json;
  # DigitalOcean's DHCP gives a droplet no resolver.
  networking.nameservers = ["8.8.8.8"];
  services.public-dns.ipv4 = droplet.public.ipv4.address;
  services.public-dns.ipv6 = lib.mapNullable (a: a.address) droplet.public.ipv6;

  # Until this server goes live (step 7b): no backups, and only staging certificates.
  systemd.timers.backup-data.wantedBy = lib.mkForce [];
  services.nginx-config.staging = lib.mkForce true;
}
```

For a **rehearsal**, those last two lines stay for good. Add a hostname of its own, and the rehearsal's fences:

```nix
  networking.hostName = lib.mkForce "rehearsal";
  containers.syncthing.autoStart = lib.mkForce false;
  systemd.services.woodpecker-agent-docker-agent.wantedBy = lib.mkForce [];
  containers.gitea.config.services.gitea.settings.mirror.ENABLED = false;
```

For a **replacement** or a **disaster**, keep the server's hostname, so that once the new server takes backups, they continue the old one's.

## 2. Create the droplet and install NixOS

Make a private directory for the secrets:

```sh
umask 077
secrets_dir=$(mktemp -d)
```

Copy the encrypted secrets from the running server:

```sh
ssh OLD sudo cat /etc/secrets.json.age > "$secrets_dir/secrets.json.age"
```

In a disaster, save the plaintext secrets JSON as `"$secrets_dir/secrets.json"` instead.

Find your SSH key's fingerprint with `doctl compute ssh-key list`. Then create the droplet; `create` prints its IP address:

```sh
./provision/provision.py create NEW FLAKE/NEW/droplet.json --ssh-key FINGERPRINT
git -C FLAKE add NEW
```

Install. This builds the configuration, so it's slow:

```sh
./provision/provision.py install FLAKE NEW root@IP \
  --known-hosts FLAKE/NEW/known_hosts \
  --encrypted-secrets "$secrets_dir/secrets.json.age"
rm -rf "$secrets_dir"
```

With plaintext secrets, pass `--secrets "$secrets_dir/secrets.json"` in place of `--encrypted-secrets`. If the age key is lost too, first make a new one with `age-keygen -o ~/.age/secrets-key.txt`; `install` encrypts the plaintext secrets to it.
Remove the directory even if the install fails.

## 3. Connect to the new machine

```sh
ssh root@IP
```

SSH asks you to trust a host key it hasn't seen. `FLAKE/NEW/known_hosts` holds the key of the Ubuntu system which `create` started from; installing NixOS replaced it, and nothing has recorded the new one. Accept it. You'll compare against it in step 7b.

## 4. Replacement only: stop the old server, and take its last backup

On your own machine, list the units which the backup covers:

```sh
nix eval --raw FLAKE#nixosConfigurations.default.config.services.backups.sources \
  --apply 's: toString (builtins.concatMap (x: x.units) (builtins.attrValues s))'
```

On the old server, stop them and the backup timer, so that nothing changes after the last backup. Then take that backup, which leaves stopped units stopped:

```sh
ssh OLD
sudo systemctl stop backup-data.timer UNITS
sudo systemctl start backup-data.service
```

Don't reboot or deploy to the old server from now on: either would start them again.
From now until step 7b, the old server's services are down, though its website still serves.
To give up and go back, delete the new droplet, then run `sudo systemctl start backup-data.timer UNITS` on the old server.

## 5. Restore

On the new machine, list the complete snapshots. The tag is `services.backups.tag`, which defaults to `server-data`:

```sh
backup-restic snapshots --tag server-data,complete
```

Choose the newest snapshot whose host is the server's hostname; it's normally the last line. For a replacement, check its time matches step 4's backup. Restore it:

```sh
restore-backup ID
```

It unpacks the snapshot and restores its databases before it replaces anything. If it fails before then, nothing has changed.

## 6. Check the data

On the new machine:

```sh
ls /preserve/gitea/data/repositories/*/
sudo -u postgres psql miniflux -c 'select count(*) from feeds;'
ls /preserve/radicale/data/collection-root/*/
ls -l /var/lib/private/woodpecker-server/woodpecker.sqlite
sha256sum /preserve/syncthing/config/cert.pem
curl -sk --resolve GITEA_HOST:443:127.0.0.1 https://GITEA_HOST/ -o /dev/null -w '%{http_code}\n'
systemctl --failed
```

Unless it's a disaster, run the same `ls -l` and `sha256sum` on the old server, with `sudo`.

Good:
- your repositories are listed;
- the feed count isn't 0;
- your calendars are listed;
- the Woodpecker database is about the old one's size, not the few kilobytes of a fresh one;
- Syncthing's certificate, which is its identity, matches the old server's;
- Gitea answers 200;
- no unit has failed.

In a replacement or a disaster, start any unit which the backup covers and which isn't running: `systemctl start UNIT`.

## 7a. Rehearsal: delete the droplet

```sh
exit
doctl compute droplet delete NEW
```

Remove `FLAKE/NEW/droplet.json` from the flake's index, or commit it to rehearse again later: `create` overwrites it.

## 7b. Replacement or disaster: go live

Point DNS at the new machine. Run `dns-sync` without `--apply` first, to check its plan only changes the A and AAAA records:

```sh
CLOUDFLARE_API_TOKEN=... ./dns-sync/dns_sync.py FLAKE --configuration NEW
CLOUDFLARE_API_TOKEN=... ./dns-sync/dns_sync.py FLAKE --configuration NEW --apply
```

In `FLAKE`, rename the old server's `nixosConfigurations.default` to `nixosConfigurations.old`, which you'll need to go back. Make `NEW` the `default`, because `deploy.sh` and `dns-sync` use that. Then delete the two "until this server goes live" lines.

Your SSH client still has the old server's host key for `DOMAIN`. Replace it with the key you accepted in step 3: remove it, connect, and check that the fingerprint SSH offers is the one `ssh-keygen -l -F IP` prints:

```sh
ssh-keygen -R DOMAIN
ssh root@DOMAIN true
```

Wait a minute after `dns-sync` for DNS to change, then deploy. The deploy starts the backup timer, and orders real certificates now that DNS points here:

```sh
./deploy.sh FLAKE DOMAIN
```

Visitors see the staging certificates until the deploy finishes.

From outside, check each site with a real certificate:
- `curl https://DOMAIN/`;
- sign in to Gitea, and to Woodpecker through Gitea;
- read a feed in Miniflux;
- sync a calendar;
- check that your Syncthing devices connect.

If a certificate is still a staging one, order it again on the new machine:

```sh
systemctl list-unit-files --no-legend 'acme-order-renew-*.service' | awk '{print $1}' | xargs systemctl start
```

For a replacement, power off the old droplet now: `doctl compute droplet-action power-off OLD_DROPLET`. Keep it, powered off, for a week or so. Until you delete it, you can go back:
1. Power off the new droplet.
2. Power on the old one.
3. Point DNS back: `CLOUDFLARE_API_TOKEN=... ./dns-sync/dns_sync.py FLAKE --configuration old --apply`.

Anything written on the new server meanwhile would be lost. When you're satisfied, delete the old droplet, `nixosConfigurations.old`, and the old server's hardware and networking files.
