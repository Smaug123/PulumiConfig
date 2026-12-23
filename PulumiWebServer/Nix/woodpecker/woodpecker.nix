{
  config,
  pkgs,
  lib,
  ...
}: let
  cfg = config.services.woodpecker-config;
  stage = config.services.deployment.stage;
  # gitea-add-user writes Woodpecker's OAuth credentials here, in Gitea's data directory, once Gitea
  # has made the application: the secret first, then the id, each renamed into place whole.
  oauthIdFile = "/preserve/gitea/data/woodpecker-oauth-id";
  oauthSecretFile = "/preserve/gitea/data/woodpecker-oauth-secret";
  agentSecretFile = "${config.services.json-secrets.secretsDir}/woodpecker_agent_secret";
  # The agent runs pipelines on a Docker of its own which runs as this user, rootless, so that what a
  # pipeline does, even escaping its container, it does as this user rather than as root. The agent
  # runs as the same user, so that it reaches the daemon's socket and no other Docker.
  dockerUser = "woodpecker-agent";
  dockerRuntimeDir = "/run/woodpecker-docker";
  dockerHost = "unix://${dockerRuntimeDir}/docker.sock";
  # The host IDs which the daemon maps its containers' users to. systemd-nspawn picks containers'
  # ranges below 0x70000000, systemd assigns nothing from there, and NixOS's automatic allocation
  # would reach it only after some 28,000 users; the daemon checks at start that nothing shares it.
  subordinateStart = 1879048192;
  subordinateCount = 65536;
  # Woodpecker's settings for step limits which Docker enforces with cgroups, by each of its names
  # for them (in Woodpecker 3.21's pipeline/backend/docker/flags.go). Rootless, the daemon has no
  # cgroup driver (see its ExecStart), so would run steps without them. An empty limit is
  # none, as is 0, except as a CPU set, where it's the first CPU; so those are allowed. The size of
  # a step's /dev/shm isn't one: it's a mount's size.
  cgroupLimits = lib.concatMap (limit: ["WOODPECKER_BACKEND_DOCKER_LIMIT_${limit}" "WOODPECKER_LIMIT_${limit}"]) ["MEM_SWAP" "MEM" "CPU_QUOTA" "CPU_SHARES" "CPU_SET"];
  noLimit = name: value: value == "" || (value == "0" && !(lib.hasSuffix "_CPU_SET" name));
  # Before the agent registers with the server, refuses what it would do other than on its own
  # Docker, or without limits it was given, wherever its environment came from, including an
  # environment file, which the configuration's assertions can't see; then checks that its Docker
  # answers. Whether the agent can use that Docker with its other settings, the agent finds out for
  # itself before it registers (see its patches).
  agentPreflight = pkgs.writeShellScript "woodpecker-agent-preflight" ''
    set -euo pipefail
    if [ "''${WOODPECKER_BACKEND:-}" != docker ]; then
      echo "WOODPECKER_BACKEND is ''${WOODPECKER_BACKEND:-unset}, not docker, so steps wouldn't run on the agent's Docker" >&2
      exit 1
    fi
    for name in ${lib.concatStringsSep " " cgroupLimits}; do
      value=''${!name:-}
      # As noLimit does.
      if [ -n "$value" ] && { [ "$value" != 0 ] || [[ "$name" = *_CPU_SET ]]; }; then
        echo "$name is set, but Woodpecker's rootless Docker can't enforce it, so would run steps without it" >&2
        exit 1
      fi
    done
    # The agent uses this in preference to DOCKER_HOST.
    if [ "''${WOODPECKER_BACKEND_DOCKER_HOST:-}" != ${lib.escapeShellArg dockerHost} ]; then
      echo "WOODPECKER_BACKEND_DOCKER_HOST is ''${WOODPECKER_BACKEND_DOCKER_HOST:-unset}, not ${dockerHost}, the agent's Docker" >&2
      exit 1
    fi
    # Without the agent's environment, as the docker command would read settings from it which
    # Woodpecker overrides with its own.
    ${pkgs.coreutils}/bin/env -i DOCKER_HOST=${lib.escapeShellArg dockerHost} HOME=/var/empty ${lib.getExe' pkgs.docker "docker"} version --format '{{.Server.Version}}' > /dev/null
  '';
in {
  options.services.woodpecker-config = {
    enable = lib.mkEnableOption "Woodpecker CI server";
    domain = lib.mkOption {
      type = lib.types.str;
      example = "example.com";
      description = lib.mdDoc "Top-level domain to configure";
    };
    subdomain = lib.mkOption {
      type = lib.types.str;
      default = "woodpecker";
      description = lib.mdDoc "Subdomain in which to put Woodpecker";
    };
    agent-subdomain = lib.mkOption {
      type = lib.types.str;
      default = "woodpecker-agent";
      description = lib.mdDoc "Subdomain to open for Woodpecker agent gRPC";
    };
    port = lib.mkOption {
      type = lib.types.port;
      description = lib.mdDoc "Woodpecker localhost port";
      default = 9001;
    };
    grpc-port = lib.mkOption {
      type = lib.types.port;
      description = lib.mdDoc "Woodpecker server-agent communication port";
      default = 9010;
    };
    admin-users = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = lib.mdDoc "List of admin usernames within the Woodpecker instance";
      default = [];
    };
  };

  config = lib.mkIf cfg.enable {
    services.woodpecker-server = {
      enable = true;
      # The server keeps its data in SQLite, its default database, but Woodpecker only includes
      # SQLite when built with the `sqlite` tag, which nixpkgs doesn't set. Without it, the server
      # exits at startup with "database driver 'sqlite3' not supported".
      package = pkgs.woodpecker-server.overrideAttrs (old: {
        tags = (old.tags or []) ++ ["sqlite"];
      });
      environment = {
        WOODPECKER_HOST = "https://${cfg.subdomain}.${cfg.domain}";
        # nginx proxies to this address. Given localhost, nginx tries [::1] too, where nothing listens.
        WOODPECKER_SERVER_ADDR = "127.0.0.1:${toString cfg.port}";
        WOODPECKER_LOG_LEVEL = "debug";
        WOODPECKER_GITEA = "true";
        WOODPECKER_GITEA_URL = "https://${config.services.gitea-container.subdomain}.${config.services.gitea-container.domain}";
        WOODPECKER_ADMIN = builtins.concatStringsSep "," cfg.admin-users;
        # The agent and nginx connect to this address. Given a name such as localhost, the agent's gRPC
        # also asks DNS for the name's service configuration, which /etc/hosts can't answer, so it
        # couldn't connect while DNS wasn't answering.
        WOODPECKER_GRPC_ADDR = "127.0.0.1:${toString cfg.grpc-port}";
        # The server runs as a dynamic user, which can't read these files, so systemd passes it
        # copies (LoadCredential, below), and %d is where they are.
        WOODPECKER_GITEA_CLIENT_FILE = "%d/gitea_client";
        WOODPECKER_GITEA_SECRET_FILE = "%d/gitea_secret";
        WOODPECKER_AGENT_SECRET_FILE = "%d/agent_secret";
      };
    };

    systemd.services.woodpecker-server = {
      serviceConfig.LoadCredential = [
        "gitea_client:${oauthIdFile}"
        "gitea_secret:${oauthSecretFile}"
        "agent_secret:${agentSecretFile}"
      ];
      # Until Gitea has made the OAuth application, as on a fresh install, there's nothing to sign in
      # with, so starting the server does nothing, rather than waiting or failing. Once the
      # credentials are written, woodpecker-credentials starts it.
      unitConfig.ConditionPathExists = [oauthIdFile oauthSecretFile];
    };

    # Starts the server again whenever gitea-add-user writes or removes the credentials: on a fresh
    # install, once Gitea has made the application, and whenever it replaces one which has gone, so
    # that the server signs in with the current one. The server reads them only as it starts.
    # PathChanged= acts on each change, unlike PathExists=, which would also start the server
    # whenever a backup stopped it.
    systemd.paths.woodpecker-credentials = {
      # A rehearsal's server is masked, so nothing may try to start it.
      enable = stage != "rehearsal";
      wantedBy = ["paths.target"];
      pathConfig.PathChanged = oauthIdFile;
    };
    systemd.services.woodpecker-credentials = {
      description = "Start Woodpecker's server with Gitea's current OAuth credentials";
      # A restore replaces Gitea's data, credentials and all, and this would start the server partway
      # through. The backups stop this unit with the others, and keep it from starting until they
      # finish, so a restore triggers it harmlessly. Several changes in a row each trigger it.
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        # Without --no-block this would wait for the server, which could be waiting for its own turn.
        ExecStart = "${pkgs.systemd}/bin/systemctl --no-block restart woodpecker-server.service";
      };
    };

    # The server runs as a dynamic user, whose state systemd keeps under /var/lib/private. The
    # agent is stopped with it, since it can do nothing while the server is stopped.
    services.backups.sources.woodpecker = {
      paths = ["/var/lib/private/woodpecker-server"];
      units = ["woodpecker-server.service" "woodpecker-agent-docker-agent.service" "woodpecker-credentials.service"];
    };

    # It could run scheduled pipelines with the real secrets.
    # The server runs scheduled pipelines from its cron, which refresh the restored users' tokens
    # with Gitea, at its public address, and fetch their commits; the credentials unit would start it.
    services.deployment.externalUnits = [
      "woodpecker-agent-docker-agent.service"
      "woodpecker-credentials.service"
      "woodpecker-server.service"
    ];

    services.woodpecker-agents = {
      agents = {
        docker-agent = {
          enable = true;
          # Woodpecker 3.21's agent ignores SIGTERM while it waits between attempts to reach the
          # server, so with the attempts below, stopping it while the server was down would wait out
          # systemd's stop timeout. The first patch has it stop at once instead.
          # It also authenticates with the server, which records it as an agent, before it loads its
          # backend, so if it then can't use Docker, it leaves that record behind: it can't keep the
          # ID the server gave it to use next time, as /etc is read-only to it. The second patch has
          # it load the backend first.
          package = pkgs.woodpecker-agent.overrideAttrs (old: {
            patches = (old.patches or []) ++ [./agent-stops-while-waiting.patch ./agent-loads-backend-before-registering.patch];
          });
          environment = {
            WOODPECKER_SERVER = "127.0.0.1:${toString cfg.grpc-port}";
            WOODPECKER_BACKEND = "docker";
            # The agent tries the server this many times, this far apart, before it exits. Woodpecker's
            # default is ten seconds in all, less than the server can take to answer when a deploy starts
            # them together, which then reported the agent as failed. Only an unreachable or silent
            # server is retried; any other error still stops the agent at once.
            WOODPECKER_CONNECT_RETRY_COUNT = "150";
            WOODPECKER_CONNECT_RETRY_DELAY = "2s";
            WOODPECKER_AGENT_SECRET_FILE = "%d/agent_secret";
            WOODPECKER_BACKEND_DOCKER_HOST = dockerHost;
          };
        };
      };
    };

    systemd.services.woodpecker-agent-docker-agent = {
      # Wanted rather than required: if Docker's start failed, a requirement would drop the
      # agent's start for good, whereas the agent's start fails, and systemd tries it again, until
      # Docker answers. Part of it, so that when Docker stops or restarts, so does the agent, rather
      # than take work it can't run.
      wants = ["woodpecker-docker.service"];
      after = ["woodpecker-docker.service"];
      partOf = ["woodpecker-docker.service"];
      serviceConfig = {
        # So that the agent's start fails, rather than the agent soon after it, unless its
        # environment is one its Docker can honour, and Docker answers.
        ExecStartPre = ["${agentPreflight}"];
        LoadCredential = ["agent_secret:${agentSecretFile}"];
        DynamicUser = lib.mkForce false;
        User = dockerUser;
        Group = dockerUser;
      };
    };

    users.users.${dockerUser} = {
      isSystemUser = true;
      group = dockerUser;
      # Where the daemon keeps its images and containers, under .local/share/docker.
      home = "/var/lib/woodpecker-docker";
      subUidRanges = [
        {
          startUid = subordinateStart;
          count = subordinateCount;
        }
      ];
      subGidRanges = [
        {
          startGid = subordinateStart;
          count = subordinateCount;
        }
      ];
    };
    users.groups.${dockerUser} = {};

    # Nothing else in the configuration may have part of the daemon's range: another user's
    # subordinate IDs, a second range for the daemon's own user, or a host user or group ID.
    assertions = let
      end = subordinateStart + subordinateCount;
      inRange = from: count: from < end && subordinateStart < from + count;
      others = lib.filterAttrs (name: _: name != dockerUser) config.users.users;
      subordinate = lib.concatLists (lib.mapAttrsToList (name: user:
        map (r: "${name}'s subordinate UIDs from ${toString r.startUid}") (lib.filter (r: inRange r.startUid r.count) user.subUidRanges)
        ++ map (r: "${name}'s subordinate GIDs from ${toString r.startGid}") (lib.filter (r: inRange r.startGid r.count) user.subGidRanges))
      others);
      hostIds =
        lib.mapAttrsToList (name: user: "user ${name}'s UID ${toString user.uid}") (lib.filterAttrs (_: user: user.uid != null && inRange user.uid 1) config.users.users)
        ++ lib.mapAttrsToList (name: group: "group ${name}'s GID ${toString group.gid}") (lib.filterAttrs (_: group: group.gid != null && inRange group.gid 1) config.users.groups);
      own = config.users.users.${dockerUser};
      environment = config.services.woodpecker-agents.agents.docker-agent.environment;
      limits = lib.filter (name: !(noLimit name (toString environment.${name}))) (lib.intersectLists cgroupLimits (lib.attrNames environment));
    in [
      {
        assertion = subordinate ++ hostIds == [];
        message = "woodpecker-config: these share the host IDs ${toString subordinateStart} to ${toString (end - 1)}, which Woodpecker's Docker maps its containers to: ${lib.concatStringsSep "; " (subordinate ++ hostIds)}";
      }
      {
        assertion =
          own.subUidRanges
          == [
            {
              startUid = subordinateStart;
              count = subordinateCount;
            }
          ]
          && own.subGidRanges
          == [
            {
              startGid = subordinateStart;
              count = subordinateCount;
            }
          ]
          # NixOS would add automatic ranges besides these.
          && !own.autoSubUidGidRange;
        message = "woodpecker-config: ${dockerUser} must have exactly one range of subordinate UIDs and one of GIDs, from ${toString subordinateStart}, of ${toString subordinateCount}, and no automatic ones";
      }
      {
        # See cgroupLimits; the agent's preflight checks its environment file for them too.
        assertion = limits == [];
        message = "woodpecker-config: Woodpecker's rootless Docker can't enforce a step's resource limits, so would run steps without them: ${lib.concatStringsSep ", " limits}";
      }
    ];

    # nixpkgs' rootless Docker runs as a login session's user service; this runs the same daemon as
    # a system service, for a system user.
    systemd.services.woodpecker-docker = {
      description = "Rootless Docker for Woodpecker's agent";
      wantedBy = ["multi-user.target"];
      # newuidmap and newgidmap, which rootlesskit uses to map the subordinate UIDs and GIDs.
      path = ["/run/wrappers"];
      environment =
        config.networking.proxy.envVars
        // {
          XDG_RUNTIME_DIR = dockerRuntimeDir;
          HOME = "/var/lib/woodpecker-docker";
        };
      # Refuses to start if anything else claims part of the range, since the daemon's containers
      # would share those host IDs: another range in /etc/subuid or /etc/subgid, where the daemon's
      # own may be given by its name or its UID, or a host user or group.
      # The configuration is checked for the same when it's evaluated (see the assertions); this
      # catches anything allocated outside it, and accounts whose IDs NixOS kept from before.
      preStart = ''
        # A failure to list the host's users or groups mustn't pass for their being none.
        set -o pipefail
        uid=$(${pkgs.coreutils}/bin/id -u ${dockerUser})
        for file in /etc/subuid /etc/subgid; do
          ${pkgs.gawk}/bin/awk -F: -v user=${dockerUser} -v uid="$uid" -v start=${toString subordinateStart} -v count=${toString subordinateCount} '
            { mine = ($1 == user || $1 == uid) }
            mine { owned++; own = ($2 == start && $3 == count) }
            !mine && $2 < start + count && start < $2 + $3 { print FILENAME ": " $0 " shares the range of " user; shared = 1 }
            END { if (owned != 1 || !own) print FILENAME ": " user " needs exactly the range " start ":" count; exit (shared || owned != 1 || !own) }
          ' "$file"
        done
        # A user's IDs are its UID and its primary GID, the third and fourth fields; a group's, its GID.
        for database in passwd group; do
          ${pkgs.getent}/bin/getent "$database" | ${pkgs.gawk}/bin/awk -F: -v database="$database" -v start=${toString subordinateStart} -v count=${toString subordinateCount} '
            {
              for (field = 3; field <= (database == "passwd" ? 4 : 3); field++) {
                if ($field >= start && $field < start + count) { print database ": " $1 " has the ID " $field ", in the range of ${dockerUser}"; shared = 1 }
              }
            }
            END { exit shared }
          '
        done
      '';
      serviceConfig = {
        User = dockerUser;
        Group = dockerUser;
        Type = "notify";
        NotifyAccess = "all";
        # systemd's cgroup driver would put containers in a login session's user slice, which a
        # system service hasn't. Asking for cgroupfs keeps Docker from choosing systemd's; rootless,
        # it then has no cgroup driver at all, so its containers stay in this service's cgroup, and
        # it can't enforce a container's resource limits (see the assertions).
        ExecStart = "${pkgs.docker}/bin/dockerd-rootless --exec-opt native.cgroupdriver=cgroupfs";
        ExecReload = "${pkgs.procps}/bin/kill -s HUP $MAINPID";
        Restart = "always";
        RestartSec = 2;
        # The daemon manages its containers' cgroups beneath its own.
        Delegate = true;
        KillMode = "mixed";
        LimitNOFILE = "infinity";
        LimitNPROC = "infinity";
        RuntimeDirectory = "woodpecker-docker";
        RuntimeDirectoryMode = "0700";
        StateDirectory = "woodpecker-docker";
        StateDirectoryMode = "0700";
      };
    };

    services.nginx.virtualHosts."${cfg.subdomain}.${cfg.domain}" = {
      forceSSL = true;
      enableACME = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString cfg.port}/";
        recommendedProxySettings = true;
        extraConfig = ''
          proxy_redirect off;
          proxy_http_version 1.1;
          proxy_buffering off;
          proxy_set_header X-Forwarded-For $remote_addr;
          proxy_set_header X-Forwarded-Proto $scheme;
        '';
      };
    };

    services.nginx.virtualHosts."${cfg.agent-subdomain}.${cfg.domain}" = {
      forceSSL = true;
      enableACME = true;
      locations."/" = {
        extraConfig = ''
          grpc_pass grpc://127.0.0.1:${toString cfg.grpc-port};
        '';
      };
    };
  };
}
