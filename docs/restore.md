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
- A droplet size whose disk holds the restored data twice over: `restore-backup` unpacks the whole snapshot before copying it into place. `backup-restic stats ID` gives a snapshot's size. `provision.py create` makes an `s-1vcpu-2gb` droplet unless you pass `--size`.

## Why the steps are as they are

- **Restore a snapshot by its ID.** `restore-backup` with no argument restores the newest snapshot from a host with this machine's hostname. A rehearsal has its own hostname, so it would find nothing.
- **A new machine's configuration says it isn't live.** `services.deployment.stage` is `pre-live` for a replacement or a disaster until it goes live, and `rehearsal` for a rehearsal. The modules fence it accordingly (see `PulumiWebServer/Nix/deployment/deployment.nix`), for the reasons below.
- **A new machine mustn't back up.** Its backup would go into the real repository: from a rehearsal, as noise; from a new server, as a snapshot of empty data under the server's hostname. So until it's live, its backup and the backup's timer are masked.
- **A new machine doesn't ask Let's Encrypt for real certificates until DNS points at it.** Before then every attempt fails, and repeated failures hit Let's Encrypt's rate limits. So it uses staging certificates until it goes live. A configuration in which a certificate names another server of its own is refused.
- **A new machine serves nothing publicly until it goes live.** Once restored, it holds the real data, perhaps with accounts or tokens which were revoked after the backup. So it admits only SSH: its firewall opens only SSH's ports, and it forwards no port to a container. (Forwarded packets never meet the firewall's rules for the host, so closing the firewall alone wouldn't close Syncthing's ports.) A configuration which admits anything more, or forwards a port any other way (`networking.nat.dmzHost`, a container's `forwardPorts`), is refused, as is one whose SSH port isn't opened by `services.openssh.openFirewall`, since the fence would close it.
- **A new machine's Gitea doesn't mirror until it goes live.** A push mirror could push a snapshot's older state over newer commits elsewhere. In a disaster, the mirror may hold the only copy of those commits.
- **A rehearsal mustn't change anything elsewhere.** It has the real server's data and credentials, so it masks the units which would act elsewhere, and nothing can start them, not even a restore:
  - Syncthing, which would sync with your real devices under the server's identity;
  - Woodpecker's server, whose cron runs scheduled pipelines against your live Gitea with the restored users' tokens, the unit which starts it when Gitea writes its credentials, and its agent, which could run pipelines with the real secrets;
  - PureGym's, Robocop's and onatrain's containers, which use your accounts with PureGym, OpenAI, GitHub and the rail data services;
  - Miniflux's container, since refreshing a feed pushes new entries to the restored integrations. Its database is on the host, so the check in step 6 still works.

  Its Gitea also sends no mail and delivers no webhooks. Any other service of yours which acts on an external account must add its units to `services.deployment.externalUnits`.
- **Mask in the configuration, not by hand.** `systemctl mask --runtime` puts its mask in `/run/systemd/system`. NixOS installs units in `/etc/systemd/system`, which takes precedence, so a runtime mask fences nothing.
- **The restore starts again only the units which were running before it.** A unit which never started, or which had failed, stays stopped, so check every unit afterwards.
- **A restore which stopped partway is different.** If `restore-backup` fails after it has begun replacing data, running it again starts every unit it covers, whether or not it was running before, apart from those which are masked.
- **Only one server may run Syncthing with the server's identity, or back up under its hostname.** In a replacement, the old server's services stop before the restore, and it's powered off once the new one is live. Before you ever power the old one on again, power off the new one.

In the commands below, replace the capitalised placeholders:
- `NEW` is the new droplet's name, and the name of its configuration in `FLAKE`;
- `IP` is the new droplet's public IPv4 address;
- `OLD` is how you SSH to the running server as a user with sudo, by its address, such as `admin@203.0.113.7`;
- `DOMAIN` is the server's domain, and `GITEA_HOST` is Gitea's, such as `gitea.example.com`;
- `UNITS` are the units which the backup covers (step 4 lists them).
- `OLD_DROPLET` is the old droplet's ID, from `doctl compute droplet list`.

## 1. Give the new droplet a configuration

In `FLAKE`, add `nixosConfigurations.NEW`.
It is the server's configuration with three changes:
- the disk layout of `nixosModules.digitalocean-disk`;
- networking from `NEW/droplet.json`;
- its stage.

`services.deployment.stage` has no default, so set it in each machine's own module, not in the configuration they share: `"live"` in `default`'s, beside its hardware and networking, and as below in `NEW`'s.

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

  # Until this server goes live (step 7b): no backups, only staging certificates, only SSH
  # from outside, and no mirroring.
  services.deployment.stage = "pre-live";
}
```

For a **rehearsal**, use the rehearsal's stage instead, and give it a hostname of its own:

```nix
  services.deployment.stage = "rehearsal";
  networking.hostName = lib.mkForce "rehearsal";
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

`install` made the new system's host key, and recorded it in `FLAKE/NEW/known_hosts`, so connect with that file rather than trusting whatever key the droplet offers:

```sh
git -C FLAKE add NEW/known_hosts
ssh -o UserKnownHostsFile=FLAKE/NEW/known_hosts -o GlobalKnownHostsFile=/dev/null -o StrictHostKeyChecking=yes root@IP
```

The `git add` stages the new key in place of Ubuntu's, which step 2 staged.

## 4. Replacement only: stop the old server, and take its last backup

On your own machine, list the units which the backup covers, which you'd start again to go back:

```sh
nix eval --raw FLAKE#nixosConfigurations.default.config.services.backups.sources \
  --apply 's: toString (builtins.concatMap (x: x.units) (builtins.attrValues s))'
```

On the old server, run `final-backup`, which only a live server has. It stops the backup timer, waits for any backup already running to finish, stops the units so that nothing changes after the last backup, and takes that backup. It prints the ID of the backup's snapshot: note it.

```sh
ssh OLD
sudo final-backup
```

Don't do this by hand. A backup already running may have captured the data before the latest changes, and `systemctl start backup-data.service` would then only wait for that backup rather than take another. `systemctl is-active` doesn't wait for it either, since a running backup is `activating`, not `active`. `final-backup` waits properly, and checks that the backup it prints is a new one.
If it fails, the units may be stopped. Run it again once you've fixed the cause.

Don't reboot or deploy to the old server from now on: either would start them again.
From now until step 7b, the old server's services are down, though its website still serves.
To give up and go back, delete the new droplet, then run `sudo systemctl start backup-data.timer UNITS` on the old server.

## 5. Restore

On the new machine, list the complete snapshots. The tag is `services.backups.tag`, which defaults to `server-data`:

```sh
backup-restic snapshots --tag server-data,complete
```

For a replacement, choose the snapshot which `final-backup` printed in step 4; an earlier one misses what changed since. Otherwise choose the newest snapshot whose host is the server's hostname; it's normally the last line. Restore it:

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

In a disaster, check each of Gitea's push mirrors first. If a mirror has commits which the restored repository lacks, fetch them into it before going live; once mirroring resumes, it would overwrite them.

Point DNS at the new machine. Run `dns-sync` without `--apply` first, to check its plan only changes the A and AAAA records:

```sh
CLOUDFLARE_API_TOKEN=... ./dns-sync/dns_sync.py FLAKE --configuration NEW
CLOUDFLARE_API_TOKEN=... ./dns-sync/dns_sync.py FLAKE --configuration NEW --apply
```

`dns-sync` changes one record at a time. If it stops partway, run it again, and it carries on from where it stopped.

In `FLAKE`, rename the old server's `nixosConfigurations.default` to `nixosConfigurations.old`, which you'll need to go back. Make `NEW` the `default`, because `deploy.sh` and `dns-sync` use that. Then set its stage to `"live"`. `services.nginx-config.staging` defaults to true, so check that the configuration now orders real certificates. This should print Let's Encrypt's production URL, `https://acme-v02.api.letsencrypt.org/directory`:

```sh
nix eval --raw FLAKE#nixosConfigurations.default.config.security.acme.defaults.server
```

Your SSH client still has the old server's host key for `DOMAIN`. Replace it with the new system's, from `FLAKE/NEW/known_hosts`:

```sh
key=$(ssh-keygen -F IP -f FLAKE/NEW/known_hosts | grep -v '^#' | sed "s/^[^ ]*/DOMAIN/")
[ -n "$key" ] && ssh-keygen -R DOMAIN && echo "$key" >> ~/.ssh/known_hosts
ssh -o StrictHostKeyChecking=yes -o ControlPath=none root@DOMAIN true
```

The second line does nothing unless the first found the key. The last connects afresh, rather than through any connection to the old server which is still open.

Wait a minute after `dns-sync` for DNS to change, then deploy. The deploy starts the backup timer, opens the firewall, forwards Syncthing's ports, and orders real certificates now that DNS points here:

```sh
./deploy.sh FLAKE DOMAIN
ssh -o StrictHostKeyChecking=yes -o ControlPath=none root@DOMAIN systemctl is-active backup-data.timer
```

The check connects afresh, as before, so that it asks the new server rather than the old one.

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

For a replacement, shut down the old server now: `ssh OLD sudo poweroff`. Check with `doctl compute droplet list` that its status becomes `off`. Keep it, switched off, for a week or so. Until you delete it, you can go back:
1. Shut down the new server.
2. Power on the old droplet: `doctl compute droplet-action power-on OLD_DROPLET`. It starts its services and backups at boot.
3. In `FLAKE`, make `old` the `default` again, and `NEW` its own configuration.
4. Point DNS back: `CLOUDFLARE_API_TOKEN=... ./dns-sync/dns_sync.py FLAKE --apply`.
5. Replace the host key for `DOMAIN` with the old server's: `ssh-keygen -R DOMAIN`, then check the fingerprint which `ssh root@DOMAIN true` offers against `ssh-keygen -l -F` with the old server's IP.

If you need to go back before the old server is shut down, whether DNS has moved entirely or only partly, skip steps 1 and 2. Instead stop the new server's units, and on the old server run `sudo systemctl start backup-data.timer UNITS`. If the flake's `default` is still the old server's, step 3 is done already.

Anything written on the new server meanwhile would be lost. When you're satisfied, delete the old droplet, `nixosConfigurations.old`, and the old server's hardware and networking files.
