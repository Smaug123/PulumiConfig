# Personal server configuration

NixOS modules for a web server, and the tools which provision it and manage its DNS.

- `PulumiWebServer/Nix` is a flake whose `nixosModules.default` holds the services, each off until a configuration enables it.
  `nixosConfigurations.example` is a complete server with placeholder values, showing what a server's own configuration has to supply.
- `provision/provision.py` creates a DigitalOcean droplet and installs a configuration on it with [nixos-anywhere](https://github.com/nix-community/nixos-anywhere).
- `deploy.sh` deploys a configuration to a running server.
- `deploy_secrets.py` encrypts a secrets file with age and uploads it to a server.
- `dns-sync/dns_sync.py` makes a Cloudflare zone's records match those which the configuration's `services.public-dns` declares.

## Development tips

`nix develop` gives a shell with the tools above.
You can format the Nix code with [Alejandra](https://github.com/kamadorueda/alejandra): `alejandra .` in that shell.
