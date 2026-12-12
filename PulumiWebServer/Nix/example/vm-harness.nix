# What a VM test of the example server needs: the droplet description, secrets with made-up values,
# and modules for the server and for a client on its network.
#
# The secrets have exactly secrets.json's keys, with made-up values, encrypted in the VM to a key
# generated there.
{pkgs}: let
  lib = pkgs.lib;
  droplet = lib.importJSON ./droplet.json;

  # secrets.json's values are all "...", which some services refuse, so each key gets a value of a
  # form most services accept, and the rest get values of the form they need.
  template = lib.importJSON ../secrets.json;
  madeUp = service: key:
    if lib.hasSuffix "email" key
    then "${service}@example.com"
    else "${service}-${lib.replaceStrings ["_"] ["-"] key}-placeholder";
  overrides = {
    robocop.github_app_id = "1";
    robocop.target_github_user_id = "1";
    # Miniflux reads this as an environment file.
    miniflux.admin_password = "ADMIN_USERNAME=admin\nADMIN_PASSWORD=miniflux-placeholder\n";
    # A repository on the server's own disk, which needs no credentials.
    # A restic REST server on the client.
    backup.repository = "rest:http://${droplet.public.ipv4.gateway}:8000/server";
    backup.environment = "";
  };
  # An override for a key which secrets.json lacks would hide that it's missing.
  unknownOverrides = lib.concatLists (lib.mapAttrsToList (service: keys:
    map (key: "${service}.${key}") (lib.filter (key: !(template ? ${service}.${key})) (lib.attrNames keys)))
  overrides);
  testSecrets = assert lib.assertMsg (unknownOverrides == []) "overrides for keys which secrets.json lacks: ${toString unknownOverrides}";
    lib.mapAttrs (service: keys:
      if service == "_ownership"
      then keys
      else lib.mapAttrs (key: _: overrides.${service}.${key} or (madeUp service key)) keys)
    template;

  secretsJson = pkgs.writeText "secrets.json" (builtins.toJSON testSecrets);
in {
  inherit droplet testSecrets;

  # The server, with the droplet's public interface on the test network.
  server = {lib, ...}: {
    # The containers' user namespaces ID-map the store, which the store shared from the machine
    # running the test can't be; a store image, as a server's store on its own disk, can.
    virtualisation.useNixStoreImage = true;
    virtualisation.writableStore = false;
    # A store image comes without the Nix database, which the containers module bind-mounts into
    # each container, and which a server always has.
    systemd.tmpfiles.rules = ["d /nix/var/nix/db 0755 root root -"];
    # This would load the image's paths into that database, but it fails on a read-only store,
    # unable to create /nix/store/.links. Every unit started afterwards retries it, as sysinit.target
    # wants it, so a switch-to-configuration would report it failed.
    systemd.services.register-nix-paths.enable = false;

    # One NIC, on the test network, with the droplet's public MAC, standing in for its public
    # interface. It's attached with QEMU's own flags rather than through virtualisation.vlans or
    # virtualisation.interfaces, because the test driver would then name it itself, and the
    # digitalocean-networking module's renaming would go untested. The test driver connects VLAN
    # 1's switch to $QEMU_VDE_SOCKET_1.
    virtualisation.vlans = lib.mkForce [];
    virtualisation.qemu.options = [
      "-device virtio-net-pci,netdev=public,mac=${droplet.public.mac}"
      ''-netdev vde,id=public,sock="$QEMU_VDE_SOCKET_1"''
    ];

    # age's output differs on every run, so the key and ciphertext are made here rather than in the
    # store, which keeps the test's derivations reproducible.
    systemd.services.example-secrets = {
      description = "Encrypt the test's secrets to a new age key";
      requiredBy = ["json-secrets.service"];
      before = ["json-secrets.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      path = [pkgs.age];
      script = ''
        (umask 077 && age-keygen -o /etc/age-key.txt)
        age -r "$(age-keygen -y /etc/age-key.txt)" -o /etc/secrets.json.age ${secretsJson}
      '';
    };
  };

  # A machine on the server's subnet, at the address the server uses as its gateway.
  client = {
    virtualisation.vlans = [1];
    networking.interfaces.eth1 = {
      ipv4.addresses = [
        {
          address = droplet.public.ipv4.gateway;
          prefixLength = droplet.public.ipv4.prefixLength;
        }
      ];
      ipv6.addresses = [
        {
          address = droplet.public.ipv6.gateway;
          prefixLength = droplet.public.ipv6.prefixLength;
        }
      ];
    };
  };
}
