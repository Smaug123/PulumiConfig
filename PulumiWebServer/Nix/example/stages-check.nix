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
  externalUnits = ["container@syncthing" "container@puregym" "container@robocop" "woodpecker-agent-docker-agent"];
  stagingServer = "https://acme-staging-v02.api.letsencrypt.org/directory";

  # What each stage does, of what the stages fence. The example asks for staging certificates, so
  # it's told not to, to show that a server which isn't live gets them anyway.
  observe = stage: let
    c =
      (example.extendModules {
        modules = [
          {
            services.deployment.stage = lib.mkForce stage;
            services.nginx-config.staging = lib.mkForce false;
          }
        ];
      })
      .config;
    gitea = c.containers.gitea.config.services.gitea.settings;
    fw = c.networking.firewall;
    masked = lib.filter (unit: !c.systemd.services.${unit}.enable) externalUnits;
  in {
    natForwards = c.networking.nat.forwardPorts;
    tcpPorts = lib.sort lib.lessThan (lib.unique fw.allowedTCPPorts);
    udpPorts = lib.unique fw.allowedUDPPorts;
    portRanges = fw.allowedTCPPortRanges ++ fw.allowedUDPPortRanges;
    stagingCertificates = c.security.acme.defaults.server == stagingServer;
    backups = c.systemd.services.backup-data.enable && c.systemd.timers.backup-data.enable;
    inherit masked;
    # Masked units can't be restarted, and systemctl fails if asked to, so the secrets mustn't ask.
    secretsRestartMasked = lib.filter (unit: lib.hasInfix "${unit}.service" c.systemd.services.json-secrets.serviceConfig.ExecStartPost) masked;
    giteaMirrors = gitea.mirror.ENABLED or true;
    giteaMails = gitea.mailer.ENABLED;
    giteaWebhookHosts = gitea.webhook.ALLOWED_HOST_LIST;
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
  ];

  checks =
    [
      # The live server must keep everything, which also shows that the checks below can fail.
      {
        ok = live.natForwards != [] && lib.all (port: lib.elem port live.tcpPorts) [22 80 443 22000];
        what = "the live server doesn't admit what it serves: TCP ${toString live.tcpPorts}, NAT ${builtins.toJSON live.natForwards}";
      }
      {
        ok = !live.stagingCertificates && live.backups && live.giteaMirrors && live.giteaMails;
        what = "the live server is fenced: ${builtins.toJSON live}";
      }
      {
        ok = live.masked == [] && preLive.masked == [];
        what = "units are masked on a server which may go live: live ${toString live.masked}, pre-live ${toString preLive.masked}";
      }
      {
        ok = preLive.giteaMails && preLive.giteaWebhookHosts == live.giteaWebhookHosts;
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
        ok = rehearsal.secretsRestartMasked == [];
        what = "a rehearsal's secrets restart masked units: ${toString rehearsal.secretsRestartMasked}";
      }
      {
        ok = !rehearsal.giteaMails && rehearsal.giteaWebhookHosts == "loopback";
        what = "a rehearsal's Gitea can mail or deliver webhooks elsewhere: mail ${lib.boolToString rehearsal.giteaMails}, webhooks to ${rehearsal.giteaWebhookHosts}";
      }
    ];
  failures = map (check: check.what) (lib.filter (check: !check.ok) checks);
in
  assert lib.assertMsg (failures == []) "deployment stages:\n${lib.concatStringsSep "\n" failures}";
    pkgs.writeText "deployment-stages" (builtins.toJSON {inherit live preLive rehearsal;})
