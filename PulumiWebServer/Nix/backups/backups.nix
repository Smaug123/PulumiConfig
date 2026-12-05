# Daily restic backups of the data which each service declares under services.backups.sources, and
# `restore-backup`, which puts a snapshot's data back in place.
#
# The repository, its password and any credentials its backend needs come from the secrets
# backup_repository (a restic repository string, such as s3:https://s3.example.com/bucket),
# backup_password and backup_environment (variable assignments, such as AWS_ACCESS_KEY_ID=...,
# which Bash reads).
#
# A backup stops the sources' units, copies their paths into a staging directory and dumps their
# PostgreSQL databases, starts the units again, and then backs up the staging directory. Every
# service's data is therefore captured at one moment, with nothing writing to it, at the cost of a
# few seconds' downtime. Only a snapshot which restic saved without error is tagged `complete`, and
# only those can be restored.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.backups;
  sources = lib.attrValues cfg.sources;
  paths = lib.concatMap (s: s.paths) sources;
  postgresDatabases = lib.concatMap (s: s.postgresDatabases) sources;
  units = lib.unique (lib.concatMap (s: s.units) sources);

  staging = "/var/lib/backup-staging";
  stagedPath = path: "${staging}/files${path}";
  postgresDump = db: "${staging}/postgres/${db}.dump";
  snapshotPaths = map stagedPath paths ++ lib.optional (postgresDatabases != []) "${staging}/postgres";

  # Restoring replaces each path whole, so no path may contain another or appear twice.
  nested = lib.filter (pair: lib.hasPrefix "${pair.b}/" pair.a) (lib.cartesianProduct {
    a = paths;
    b = paths;
  });
  duplicates = lib.unique (lib.filter (path: lib.count (p: p == path) paths > 1) paths);

  secrets = config.services.json-secrets.secretsDir;
  postgres = config.services.postgresql.package;
  usesPostgres = postgresDatabases != [];

  # Shared by both scripts: the lock which keeps a backup and a restore from interleaving, restic
  # with the repository's credentials (which nothing else sees), and the units' stopping and
  # starting.
  common = ''
    exec 9>/run/backups.lock
    flock 9

    restic() {
      (
        set -a
        # shellcheck disable=SC1091
        source ${secrets}/backup_environment
        set +a
        export RESTIC_REPOSITORY_FILE=${secrets}/backup_repository
        export RESTIC_PASSWORD_FILE=${secrets}/backup_password
        export RESTIC_CACHE_DIR=/var/cache/restic
        exec ${lib.getExe cfg.package} "$@"
      )
    }

    as_postgres() {
      runuser -u postgres -- env -i PATH=${postgres}/bin "$@"
    }

    units=(${lib.escapeShellArgs units})

    stop_units() {
      if [ ''${#units[@]} -eq 0 ]; then
        return
      fi
      systemctl stop "''${units[@]}"
      # A unit which something else wants can be started again as soon as it stops, and would then
      # write to its data while it's copied or replaced.
      for unit in "''${units[@]}"; do
        state=$(systemctl show --property=ActiveState --value "$unit")
        if [ "$state" != inactive ] && [ "$state" != failed ]; then
          echo "$unit is $state after being stopped" >&2
          return 1
        fi
      done
    }

    start_units() {
      if [ ''${#units[@]} -gt 0 ]; then
        systemctl start "''${units[@]}"
      fi
    }
  '';

  runtimeInputs = [pkgs.coreutils pkgs.gawk pkgs.util-linux pkgs.systemd pkgs.rsync] ++ lib.optional usesPostgres postgres;
  rsync = "rsync --archive --hard-links --acls --xattrs --numeric-ids --delete";

  backup = pkgs.writeShellApplication {
    name = "backup-data";
    runtimeInputs = runtimeInputs ++ [pkgs.jq];
    text =
      common
      + ''
        restic cat config --no-lock > /dev/null || {
          status=$?
          # 10 means there's no repository there, as opposed to one which can't be reached.
          if [ "$status" -ne 10 ]; then
            exit "$status"
          fi
          restic init
        }

        mkdir -p ${staging}/files ${staging}/postgres
        chmod 0700 ${staging}

        trap start_units EXIT
        stop_units
      ''
      + lib.concatMapStrings (path: ''
        if [ -d ${lib.escapeShellArg path} ]; then
          mkdir -p ${lib.escapeShellArg (stagedPath path)}
          ${rsync} ${lib.escapeShellArg "${path}/"} ${lib.escapeShellArg "${stagedPath path}/"}
        elif [ -e ${lib.escapeShellArg path} ]; then
          mkdir -p "$(dirname ${lib.escapeShellArg (stagedPath path)})"
          ${rsync} ${lib.escapeShellArg path} ${lib.escapeShellArg (stagedPath path)}
        else
          echo "backup-data: ${path} doesn't exist" >&2
          exit 1
        fi
      '')
      paths
      + lib.concatMapStrings (db: ''
        as_postgres pg_dump --format=custom ${lib.escapeShellArg db} > ${lib.escapeShellArg (postgresDump db)}
      '')
      postgresDatabases
      + ''
        trap - EXIT
        start_units

        # restic exits 3 when it saved a snapshot but couldn't read some files, and pipefail then
        # stops the script before that snapshot is tagged.
        snapshot=$(restic backup --json --quiet ${lib.escapeShellArgs snapshotPaths} \
          | jq --raw-output 'select(.message_type == "summary") | .snapshot_id')
        if [ -z "$snapshot" ]; then
          echo "backup-data: restic reported no snapshot" >&2
          exit 1
        fi
        restic tag --add complete "$snapshot"

        # Complete and incomplete snapshots are kept separately, so that incomplete ones can't
        # count towards keeping a day, week or month.
        restic forget --group-by host,paths,tags --keep-daily 7 --keep-weekly 5 --keep-monthly 12 --prune
        restic check --read-data-subset=10%
      '';
  };

  restore = pkgs.writeShellApplication {
    name = "restore-backup";
    inherit runtimeInputs;
    text =
      common
      + ''
        # Usage: restore-backup [snapshot], restoring the latest complete snapshot by default.
        snapshot=''${1:-latest}

        # The snapshot is restored somewhere else first, so that nothing is replaced unless the whole
        # snapshot could be read.
        work=$(mktemp -d /var/lib/restore-backup.XXXXXX)
        trap 'rm -rf "$work"' EXIT
        restic restore "$snapshot" --tag complete --target "$work"
        for path in ${lib.escapeShellArgs (map stagedPath paths ++ map postgresDump postgresDatabases)}; do
          if [ ! -e "$work$path" ]; then
            echo "restore-backup: snapshot $snapshot has no $path" >&2
            exit 1
          fi
        done

        # Replacing a path's contents would also delete the contents of any filesystem mounted
        # inside it. A path which is itself a mount point is fine: its contents are replaced in place.
        for path in ${lib.escapeShellArgs paths}; do
          mounted=$(findmnt --list --noheadings --output TARGET | awk -v p="$path" 'index($0, p "/") == 1')
          if [ -n "$mounted" ]; then
            echo "restore-backup: filesystems are mounted inside $path, so nothing was replaced:" >&2
            echo "$mounted" >&2
            exit 1
          fi
        done

        stop_units
      ''
      + lib.concatMapStrings (path: ''
        if [ -d "$work"${lib.escapeShellArg (stagedPath path)} ]; then
          mkdir -p ${lib.escapeShellArg path}
          ${rsync} "$work"${lib.escapeShellArg "${stagedPath path}/"} ${lib.escapeShellArg "${path}/"}
        else
          rm -rf ${lib.escapeShellArg path}
          mkdir -p "$(dirname ${lib.escapeShellArg path})"
          ${rsync} "$work"${lib.escapeShellArg (stagedPath path)} ${lib.escapeShellArg path}
        fi
      '')
      paths
      + lib.concatMapStrings (db: let
        restoring = "${db}_restoring";
      in ''
        # The dump goes into a new database, which replaces the old one only once it's complete, so
        # that nothing the old one has and the dump lacks survives.
        owner=$(as_postgres psql --no-psqlrc --tuples-only --no-align --set=ON_ERROR_STOP=1 \
          --set=db=${lib.escapeShellArg db} <<'EOF'
        SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = :'db';
        EOF
        )
        if [ -z "$owner" ]; then
          echo "restore-backup: there's no database ${db} to replace" >&2
          exit 1
        fi
        as_postgres dropdb --if-exists ${lib.escapeShellArg restoring}
        as_postgres createdb --owner="$owner" ${lib.escapeShellArg restoring}
        as_postgres pg_restore --single-transaction --exit-on-error \
          --dbname=${lib.escapeShellArg restoring} < "$work"${lib.escapeShellArg (postgresDump db)}
        as_postgres dropdb ${lib.escapeShellArg db}
        as_postgres psql --no-psqlrc --set=ON_ERROR_STOP=1 \
          --set=from=${lib.escapeShellArg restoring} --set=to=${lib.escapeShellArg db} <<'EOF'
        ALTER DATABASE :"from" RENAME TO :"to";
        EOF
      '')
      postgresDatabases
      + ''
        start_units
      '';
  };
in {
  options.services.backups = {
    enable = lib.mkEnableOption "daily restic backups of the services' data";

    package = lib.mkPackageOption pkgs "restic" {};

    sources = lib.mkOption {
      default = {};
      description = lib.mdDoc "The data to back up, by service. Each service module declares its own.";
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          paths = lib.mkOption {
            type = lib.types.listOf (lib.types.strMatching "/.*[^/]");
            default = [];
            description = lib.mdDoc "Directories and files to back up. Restoring replaces the contents of each.";
          };
          postgresDatabases = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [];
            description = lib.mdDoc ''
              PostgreSQL databases on the host, backed up with pg_dump. Restoring replaces each with
              a new database, owned by the old one's owner.
            '';
          };
          units = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [];
            description = lib.mdDoc ''
              The units which write this data, which are stopped while it's copied for a backup and
              while it's restored, and any units which would start them again in the meantime.
            '';
          };
        };
      });
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = nested == [];
        message = "services.backups.sources: restoring replaces each path whole, so none may contain another: ${
          lib.concatMapStringsSep ", " (pair: "${pair.a} is in ${pair.b}") nested
        }";
      }
      {
        assertion = duplicates == [];
        message = "services.backups.sources: paths appear more than once: ${toString duplicates}";
      }
    ];

    systemd.services.backup-data = {
      description = "Back up the services' data with restic";
      after = ["json-secrets.service" "network-online.target"];
      wants = ["json-secrets.service" "network-online.target"];
      # A deploy which changes the backup shouldn't run one.
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe backup;
        CacheDirectory = "restic";
        CacheDirectoryMode = "0700";
      };
    };

    systemd.timers.backup-data = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = "daily";
        RandomizedDelaySec = "1h";
        Persistent = true;
      };
    };

    environment.systemPackages = [restore];
  };
}
