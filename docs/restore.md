# Restoring a server from its backup

How to build a server on a new droplet and put the newest backup's data on it. The same steps serve three purposes:

- **A rehearsal:** check that the backup restores, on a throwaway droplet, without touching the running server.
- **A replacement:** move the running server onto a new droplet, keeping the old one as a fallback until the new one has proved itself.
- **A disaster:** the server is gone, and the backup is all that's left.

The backup holds the data of the services listed under `services.backups.sources` (see `PulumiWebServer/Nix/backups/backups.nix`).
Everything else comes from the configuration, or starts afresh: the website, certificates, Prometheus's metrics and Grafana's state.

## What you need

- A shell in this repository's dev shell (`nix develop`), with `doctl` signed in (`doctl auth init`).
- The server's own flake (see `deploy.sh`), called `FLAKE` below.
- The secrets, which hold the backup repository's address and password, so without them the backup can't be read. You need one of these:
  - the running server's `/etc/secrets.json.age`, together with the age key it's encrypted to (by default `~/.age/secrets-key.txt`);
  - the plaintext secrets JSON, kept somewhere other than the server, such as a password manager.
- For a replacement or a disaster, a Cloudflare API token for `dns-sync` (see `dns-sync/dns_sync.py`).

## Why the steps are as they are

- **Restore a snapshot by its ID.** `restore-backup` with no argument restores the newest snapshot from a host with this machine's hostname. A rehearsal's hostname differs from the server's, so it would find nothing. A new server with the old one's hostname might find a snapshot of its own, empty data.
- **Keep the new machine from backing up until it's restored.** Its backup would go into the real repository: from a rehearsal, as noise; from a new server, as an empty snapshot under the server's hostname.
- **Run only one Syncthing with the server's identity at a time.** Once the restore has put the server's Syncthing data in place, a second copy would sync with your real devices.
- **The restore starts again only the units which were running before it.** Units which are stopped beforehand stay stopped afterwards, so stopping Syncthing and the backup timer first keeps them stopped. A unit which had failed before the restore also stays stopped, so check every unit afterwards.
- **A restored server has the real server's credentials and settings,** such as Gitea's mirrors. Don't leave a rehearsal running longer than the checks take.

In the commands below, replace the capitalised placeholders:
- `NEW` is the new droplet's name, and the name of its configuration in `FLAKE`;
- `IP` is the new droplet's public IPv4 address;
- `OLD` is how you SSH to the running server as a user with sudo, such as `admin@203.0.113.7`;
- `DOMAIN` is the server's domain, and `GITEA_HOST` is Gitea's, such as `gitea.example.com`;
- `UNITS` are the units which the backup covers (step 4 lists them).

## 1. Give the new droplet a configuration

In `FLAKE`, add `nixosConfigurations.NEW`: the server's configuration, with the disk layout of `nixosModules.digitalocean-disk` and networking from `NEW/droplet.json`.
`PulumiWebServer/Nix/example/configuration.nix` shows how. In outline, with whatever else `default` has, apart from its hardware and networking:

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
  services.public-dns.ipv4 = droplet.public.ipv4.address;
  services.public-dns.ipv6 = lib.mapNullable (a: a.address) droplet.public.ipv6;
}
```

For a **rehearsal**, also give it a hostname of its own, and staging certificates. The domain's DNS points at the real server, so real certificates can't be issued, and staging keeps the failed attempts off the production rate limits:

```nix
  networking.hostName = lib.mkForce "rehearsal";
  services.nginx-config.staging = lib.mkForce true;
```

For a **replacement** or a **disaster**, keep the server's hostname, so that once the new server takes backups, they continue the old one's.

## 2. Create the droplet and install NixOS

Get the secrets. From the running server:

```sh
ssh OLD sudo cat /etc/secrets.json.age > /tmp/server-secrets.json.age
```

Or, in a disaster, save the plaintext secrets JSON to `/tmp/server-secrets.json` instead.

Find your SSH key's fingerprint with `doctl compute ssh-key list`, then create the droplet. `create` prints the droplet's IP address.

```sh
./provision/provision.py create NEW FLAKE/NEW/droplet.json --ssh-key FINGERPRINT
git -C FLAKE add NEW
```

Install. This builds the configuration, so it's slow:

```sh
./provision/provision.py install FLAKE NEW root@IP \
  --known-hosts FLAKE/NEW/known_hosts \
  --encrypted-secrets /tmp/server-secrets.json.age
```

With plaintext secrets, pass `--secrets /tmp/server-secrets.json` instead of `--encrypted-secrets`.
If the age key is lost too, make a new one first with `age-keygen -o ~/.age/secrets-key.txt`. `install` encrypts the plaintext secrets to it.

## 3. Stop the new machine's backups and Syncthing

Do this as soon as the droplet has rebooted into NixOS:

```sh
ssh root@IP
systemctl stop backup-data.timer container@syncthing
systemctl mask --runtime backup-data.timer container@syncthing
```

Don't reboot the new machine until step 7, because a reboot removes these runtime masks.

## 4. Replacement only: stop the old server, and take its last backup

On the old server, stop every unit which the backup covers, and its backup timer, so that nothing changes after its last backup.
On your own machine, this lists those units:

```sh
nix eval --raw FLAKE#nixosConfigurations.default.config.services.backups.sources \
  --apply 's: toString (builtins.concatMap (x: x.units) (builtins.attrValues s))'
```

On the old server, stop and mask them, then take the backup. The backup leaves stopped units stopped:

```sh
ssh OLD
sudo systemctl stop backup-data.timer UNITS
sudo systemctl mask --runtime backup-data.timer UNITS
sudo systemctl start backup-data.service
```

From now until step 7, the old server's services are down; its website still serves.
To give up and go back: `sudo systemctl unmask --runtime backup-data.timer UNITS`, then `sudo systemctl start backup-data.timer UNITS`. Delete the new droplet afterwards.

## 5. Restore

On the new machine, list the complete snapshots. The tag is `services.backups.tag`, which defaults to `server-data`:

```sh
backup-restic snapshots --tag server-data,complete
```

Choose the newest snapshot whose host is the server's hostname. It's normally the last line. For a replacement, check its time matches the backup from step 4. Restore it:

```sh
restore-backup ID
```

It unpacks the snapshot and restores its databases before it replaces anything. If it fails before that point, nothing has changed.

## 6. Check the data

On the new machine:

```sh
ls /preserve/gitea/data/repositories/*/
sudo -u postgres psql miniflux -c 'select count(*) from feeds;'
ls /preserve/radicale/data/collection-root/*/
ls -l /var/lib/private/woodpecker-server/woodpecker.sqlite
curl -sk --resolve GITEA_HOST:443:127.0.0.1 https://GITEA_HOST/ -o /dev/null -w '%{http_code}\n'
systemctl --failed
```

Good:
- your repositories are listed;
- the feed count isn't 0;
- your calendars are listed;
- the Woodpecker database exists;
- Gitea answers 200;
- no unit has failed.

If a unit which the backup covers isn't running, apart from Syncthing, start it.

## 7a. Rehearsal: delete the droplet

```sh
exit
doctl compute droplet delete NEW
rm /tmp/server-secrets.json.age
```

Remove `FLAKE/NEW/droplet.json` from the flake's index, or commit it to rehearse again later: `create` overwrites it.

## 7b. Replacement or disaster: go live

On the new machine, start Syncthing and the backups. Its first backup comes at the next daily run.

```sh
systemctl unmask --runtime backup-data.timer container@syncthing
systemctl start backup-data.timer container@syncthing
```

Point DNS at the new machine. Run `dns-sync` without `--apply` first, to check its plan only changes the A and AAAA records:

```sh
CLOUDFLARE_API_TOKEN=... ./dns-sync/dns_sync.py FLAKE --configuration NEW
CLOUDFLARE_API_TOKEN=... ./dns-sync/dns_sync.py FLAKE --configuration NEW --apply
```

The new machine's certificates can only be issued now that DNS points at it. Wait a minute, then on the new machine order them:

```sh
systemctl list-unit-files --no-legend 'acme-order-renew-*.service' | awk '{print $1}' | xargs systemctl start
systemctl --failed
```

Your SSH client still has the old server's host key for `DOMAIN`. Remove it with `ssh-keygen -R DOMAIN`. On your next connection, check that the key offered matches `ssh-keygen -lf FLAKE/NEW/known_hosts`.

From outside, check each site with a real certificate:
- `curl https://DOMAIN/`;
- sign in to Gitea, and to Woodpecker through Gitea;
- read a feed in Miniflux;
- sync a calendar;
- check that your Syncthing devices connect.

Make `NEW` the flake's `nixosConfigurations.default`, because `deploy.sh` and `dns-sync` use that by default. Remove the old server's hardware and networking files.

For a replacement, keep the old droplet for a week or so. Until you delete it, you can go back:
- point DNS back with `dns-sync` and the old configuration;
- on the old server, unmask and start what step 4 stopped.

Anything written on the new server meanwhile would be lost. When you're satisfied, delete the old droplet, and `/tmp/server-secrets.json.age`.
