# Evaluates the example server at each deployment stage, and checks what each stage fences. A server
# which isn't live holds the real data and credentials, so it must admit only SSH from outside, take
# no backups, order only staging certificates, and keep Gitea from mirroring; a rehearsal, which
# never goes live, must also start nothing which would act elsewhere. A live server keeps everything.
#
# Evaluating the result's drvPath fails, listing what's wrong, unless every stage fences what it should.
{
  pkgs,
  example,
}: let
  lib = pkgs.lib;

  # The units which would act elsewhere, under the server's identity or with its credentials. They're
  # named here rather than taken from the configuration, so that a module which stops declaring one
  # fails the check.
  externalUnits = [
    "container@miniflux"
    "container@onatrain"
    "container@puregym"
    "container@robocop"
    "container@syncthing"
    "woodpecker-agent-docker-agent"
    "woodpecker-credentials"
    "woodpecker-server"
  ];
  stagingServer = "https://acme-staging-v02.api.letsencrypt.org/directory";
  productionServer = "https://acme-v02.api.letsencrypt.org/directory";

  at = stage: modules:
    (example.extendModules {
      modules =
        [
          {
            services.deployment.stage = lib.mkForce stage;
            services.nginx-config.staging = lib.mkForce false;
          }
        ]
        ++ modules;
    })
    .config;
  # The messages of the assertions which fail, which refuse the configuration.
  refusals = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);

  # What each stage does, of what the stages fence. The example asks for staging certificates, so
  # it's told not to, to show that a server which isn't live gets them anyway.
  observe = stage: let
    c = at stage [];
    gitea = c.containers.gitea.config.services.gitea.settings;
    certificateServers = lib.unique (lib.mapAttrsToList (_: cert: cert.server) c.security.acme.certs);
    fw = c.networking.firewall;
    masked = lib.filter (unit: !c.systemd.services.${unit}.enable) externalUnits;
  in {
    natForwards = c.networking.nat.forwardPorts;
    tcpPorts = lib.sort lib.lessThan (lib.unique fw.allowedTCPPorts);
    udpPorts = lib.unique fw.allowedUDPPorts;
    portRanges = fw.allowedTCPPortRanges ++ fw.allowedUDPPortRanges;
    # Every certificate's, since one can have a server of its own.
    stagingCertificates = certificateServers == [stagingServer];
    productionCertificates = certificateServers == [productionServer];
    finalBackup = lib.any (p: (p.name or "") == "final-backup") c.environment.systemPackages;
    # gitea-add-user's credentials restart the server through this.
    credentialsPath = c.systemd.paths.woodpecker-credentials.enable;
    backups = c.systemd.services.backup-data.enable && c.systemd.timers.backup-data.enable;
    inherit masked;
    # Masked units can't be restarted, and systemctl fails if asked to, so the secrets mustn't ask.
    secretsRestartMasked = lib.filter (unit: lib.hasInfix "${unit}.service" c.systemd.services.json-secrets.serviceConfig.ExecStartPost) masked;
    giteaMirrors = gitea.mirror.ENABLED or true;
    giteaMails = gitea.mailer.ENABLED;
    giteaWebhooks = !(gitea.security.DISABLE_WEBHOOKS or false);
  };

  live = observe "live";
  preLive = observe "pre-live";
  rehearsal = observe "rehearsal";

  notLive = name: o: [
    {
      ok = o.natForwards == [];
      what = "${name} forwards ports to containers: ${builtins.toJSON o.natForwards}";
    }
    {
      ok = o.tcpPorts == [22] && o.udpPorts == [] && o.portRanges == [];
      what = "${name} admits more than SSH: TCP ${toString o.tcpPorts}, UDP ${toString o.udpPorts}, ranges ${builtins.toJSON o.portRanges}";
    }
    {
      ok = o.stagingCertificates;
      what = "${name} orders real certificates";
    }
    {
      ok = !o.backups;
      what = "${name} can back up";
    }
    {
      ok = !o.giteaMirrors;
      what = "${name}'s Gitea mirrors";
    }
    {
      ok = !o.finalBackup;
      what = "${name} has final-backup, which would stop its services and then find the backup masked";
    }
  ];

  # Settings which would reach past the fences: ports admitted on the public interface, an interface
  # trusted wholesale, and a certificate with a production server of its own. A server which isn't
  # live must refuse them; a live one may have them.
  escapes = {
    "a port on the public interface" = {networking.firewall.interfaces.public.allowedTCPPorts = [443];};
    "a trusted public interface" = {networking.firewall.trustedInterfaces = ["public"];};
    "a certificate with a production server" = {security.acme.certs."my.domain.example.com".server = productionServer;};
    # mkForce at the same priority as the fence's concatenates rather than overriding it.
    "a forced extra port" = {networking.firewall.allowedTCPPorts = lib.mkForce [443];};
    "a forced NAT forward" = {
      networking.nat.forwardPorts = lib.mkForce [
        {
          sourcePort = 2222;
          destination = "192.168.100.3:22";
          proto = "tcp";
        }
      ];
    };
    "a DMZ host" = {networking.nat.dmzHost = "192.168.100.3";};
    "a container's forwarded port" = {
      containers.gitea.forwardPorts = [
        {
          hostPort = 2222;
          containerPort = 22;
          protocol = "tcp";
        }
      ];
    };
    # The fence admits SSH's ports only if SSH opens them itself, so the server would be unreachable.
    "SSH's port opened by hand" = {
      services.openssh.openFirewall = false;
      networking.firewall.allowedTCPPorts = [22];
    };
  };
  unrefused = lib.attrNames (lib.filterAttrs (_: module: refusals (at "pre-live" [module]) == []) escapes);
  liveRefusals = refusals (at "live" (lib.attrValues escapes));

  checks =
    [
      # The live server must keep everything, which also shows that the checks below can fail.
      {
        ok = live.natForwards != [] && lib.all (port: lib.elem port live.tcpPorts) [22 80 443 22000];
        what = "the live server doesn't admit what it serves: TCP ${toString live.tcpPorts}, NAT ${builtins.toJSON live.natForwards}";
      }
      {
        ok = live.productionCertificates && live.backups && live.giteaMirrors && live.giteaMails && live.giteaWebhooks && live.finalBackup && live.credentialsPath;
        what = "the live server is fenced: ${builtins.toJSON live}";
      }
      {
        ok = preLive.credentialsPath;
        what = "a pre-live server can't start Woodpecker once restored";
      }
      {
        ok = unrefused == [];
        what = "a pre-live server accepts settings which reach past its fences: ${lib.concatStringsSep "; " unrefused}";
      }
      {
        ok = liveRefusals == [];
        what = "the live server refuses settings it may have: ${lib.concatStringsSep "; " liveRefusals}";
      }
      {
        ok = live.masked == [] && preLive.masked == [];
        what = "units are masked on a server which may go live: live ${toString live.masked}, pre-live ${toString preLive.masked}";
      }
      {
        ok = preLive.giteaMails && preLive.giteaWebhooks;
        what = "a pre-live server's Gitea can't mail or deliver webhooks, which it needs once restored";
      }
    ]
    ++ notLive "a pre-live server" preLive
    ++ notLive "a rehearsal" rehearsal
    ++ [
      {
        ok = rehearsal.masked == externalUnits;
        what = "a rehearsal leaves units which act elsewhere unmasked: ${toString (lib.subtractLists rehearsal.masked externalUnits)}";
      }
      {
        ok = !rehearsal.credentialsPath;
        what = "a rehearsal would start Woodpecker's server when gitea-add-user writes its credentials";
      }
      {
        ok = rehearsal.secretsRestartMasked == [];
        what = "a rehearsal's secrets restart masked units: ${toString rehearsal.secretsRestartMasked}";
      }
      {
        # Gitea's default egress mode lets webhooks reach any public address, whatever the allow
        # list says, so they're turned off.
        ok = !rehearsal.giteaMails && !rehearsal.giteaWebhooks;
        what = "a rehearsal's Gitea can mail or deliver webhooks elsewhere: mail ${lib.boolToString rehearsal.giteaMails}, webhooks ${lib.boolToString rehearsal.giteaWebhooks}";
      }
    ];
  failures = map (check: check.what) (lib.filter (check: !check.ok) checks);
in
  assert lib.assertMsg (failures == []) "deployment stages:\n${lib.concatStringsSep "\n" failures}";
    pkgs.writeText "deployment-stages" (builtins.toJSON {inherit live preLive rehearsal;})
