# Personal server configuration

NixOS modules for a web server, and the tools which provision it and manage its DNS.

- `PulumiWebServer/Nix` is a flake whose `nixosModules.default` holds the server's services.
  Importing it turns on nginx (serving a website on ports 80 and 443, so a configuration must give it a domain, an ACME email and the site), OpenSSH and Docker; every other service is off until a configuration enables it.
  `nixosConfigurations.example` is a complete server with placeholder values, showing what a server's own configuration has to supply.
  `checks.<system>.example-vm` boots it in a VM and checks that its sites answer over HTTPS.
- `provision/provision.py` creates a DigitalOcean droplet and installs a configuration on it with [nixos-anywhere](https://github.com/nix-community/nixos-anywhere).
- `deploy.sh` deploys a configuration to a running server.
- `deploy_secrets.py` encrypts a secrets file with age and uploads it to a server.
- [DMARC collection](PulumiWebServer/Nix/dmarc/README.md) copies a dedicated local Maildir for private offline review.
- `dns-sync/dns_sync.py` makes the Cloudflare records it manages match those which the configuration's `services.public-dns` declares.
  It leaves other records alone, and stops if one conflicts with a declared record, unless told to adopt it.
- `docs/restore.md` says how to build a server on a new droplet from the backup: to rehearse a restore, to move the server, or to recover it.

## Development tips

`nix develop` gives a shell with the tools above.
You can format the Nix code with [Alejandra](https://github.com/kamadorueda/alejandra): `alejandra .` in that shell.
