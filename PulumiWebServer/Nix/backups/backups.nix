# Daily restic backups of the data which each service declares under services.backups.sources, and
# `restore-backup`, which puts a snapshot's data back in place.
#
# The repository, its password and any credentials its backend needs come from the secrets
# backup_repository (a restic repository string, such as s3:https://s3.example.com/bucket),
# backup_password and backup_environment (variable assignments, such as AWS_ACCESS_KEY_ID=...,
# which Bash reads).
#
# A backup stops the sources' units, copies their directories into a fresh staging directory and
# dumps their PostgreSQL databases, starts again the units which were running, and then backs up
# the staging directory. Every service's data is therefore captured at one moment, with nothing
# writing to it, at the cost of a few seconds' downtime. Every snapshot is tagged with `tag`, and
# only one which restic saved without error is also tagged `complete`; only those can be restored.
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
  usesPostgres = postgresDatabases != [];

  # Where backups copy the data and restores unpack snapshots. Both are emptied by each run.
  staging = "/var/lib/backup-staging";
  restoring = "/var/lib/backup-restore";
  stagedPath = path: "${staging}/files${path}";
  postgresDump = db: "${staging}/postgres/${db}.dump";
  snapshotPaths = map stagedPath paths ++ map postgresDump postgresDatabases;

  overlaps = a: b: a == b || lib.hasPrefix "${a}/" b || lib.hasPrefix "${b}/" a;
  # Restoring empties each path, so no path may contain another, appear twice, or contain or lie in
  # the directories where the scripts work.
  overlapping = lib.filter (pair: pair.a < pair.b && overlaps pair.a pair.b) (lib.cartesianProduct {
    a = paths;
    b = paths;
  });
  duplicates = lib.unique (lib.filter (path: lib.count (p: p == path) paths > 1) paths);
  inWorkingDirectories = lib.filter (path: overlaps path staging || overlaps path restoring) paths;

  secrets = config.services.json-secrets.secretsDir;
  postgres = config.services.postgresql.package;

  # Shared by both scripts: the lock which keeps a backup and a restore from interleaving, restic
  # with the repository's credentials (which nothing else sees), and the checks and unit handling
  # which both need.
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

    psql_value() {
      as_postgres psql --no-psqlrc --tuples-only --no-align --set=ON_ERROR_STOP=1 "$@"
    }

    fail() {
      echo "$(basename "$0"): $*" >&2
      exit 1
    }

    paths=(${lib.escapeShellArgs paths})

    # Each path must be its own canonical name, so that no symlink makes it alias another
    # directory, or hides a filesystem mounted inside it from the check before restoring.
    for path in "''${paths[@]}"; do
      if [ "$(realpath --canonicalize-missing "$path")" != "$path" ]; then
        fail "$path isn't a canonical path"
      fi
    done

    units=(${lib.escapeShellArgs units})
    running=()

    # Stops every unit, after noting which were running, so that only those are started again.
    stop_units() {
      if [ ''${#units[@]} -eq 0 ]; then
        return
      fi
      for unit in "''${units[@]}"; do
        case "$(systemctl show --property=ActiveState --value "$unit")" in
          active | activating | reloading) running+=("$unit") ;;
        esac
      done
      systemctl stop "''${units[@]}"
      # A unit which something else wants can be started again as soon as it stops, and would then
      # write to its data while it's copied or replaced.
      for unit in "''${units[@]}"; do
        state=$(systemctl show --property=ActiveState --value "$unit")
        if [ "$state" != inactive ] && [ "$state" != failed ]; then
          fail "$unit is $state after being stopped"
        fi
      done
    }

    start_units() {
      if [ ''${#running[@]} -gt 0 ]; then
        systemctl start "''${running[@]}"
      fi
    }
  '';

  runtimeInputs = [pkgs.coreutils pkgs.findutils pkgs.gawk pkgs.util-linux pkgs.systemd pkgs.jq] ++ lib.optional usesPostgres postgres;

  backup = pkgs.writeShellApplication {
    name = "backup-data";
    inherit runtimeInputs;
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

        for path in "''${paths[@]}"; do
          if [ ! -d "$path" ]; then
            fail "$path isn't a directory"
          fi
        done
      ''
      + lib.concatMapStrings (db: ''
        # A dump restored into a new database brings back the database's contents, but not its own
        # settings or permissions.
        plain=$(psql_value --set=db=${lib.escapeShellArg db} <<'EOF'
        SELECT d.datacl IS NULL AND NOT EXISTS (SELECT FROM pg_db_role_setting s WHERE s.setdatabase = d.oid)
        FROM pg_database d WHERE d.datname = :'db';
        EOF
        )
        if [ "$plain" != t ]; then
          fail "database ${db} doesn't exist, or has settings or permissions of its own, which restoring wouldn't bring back"
        fi
      '')
      postgresDatabases
      + ''
        rm -rf ${staging}
        mkdir -m 0700 ${staging}
        mkdir ${staging}/files ${staging}/postgres
        trap 'start_units; rm -rf ${staging}' EXIT
        stop_units
        for path in "''${paths[@]}"; do
          mkdir -p "${staging}/files$path"
          cp --archive "$path/." "${staging}/files$path/"
        done
      ''
      + lib.concatMapStrings (db: ''
        as_postgres pg_dump --format=custom ${lib.escapeShellArg db} > ${lib.escapeShellArg (postgresDump db)}
      '')
      postgresDatabases
      + ''
        trap 'rm -rf ${staging}' EXIT
        start_units

        # restic exits 3 when it saved a snapshot but couldn't read some files, and pipefail then
        # stops the script before that snapshot is tagged complete.
        snapshot=$(restic backup --json --quiet --tag ${cfg.tag} ${lib.escapeShellArgs snapshotPaths} \
          | jq --raw-output 'select(.message_type == "summary") | .snapshot_id')
        if [ -z "$snapshot" ]; then
          fail "restic reported no snapshot"
        fi
        restic tag --add complete "$snapshot"

        # Only this job's snapshots are pruned. Complete and incomplete ones are kept separately, so
        # that incomplete ones can't count towards keeping a day, week or month.
        restic forget --tag ${cfg.tag} --group-by host,paths,tags \
          --keep-daily 7 --keep-weekly 5 --keep-monthly 12 --prune
        restic check --read-data-subset=10%
      '';
  };

  restore = pkgs.writeShellApplication {
    name = "restore-backup";
    inherit runtimeInputs;
    text =
      common
      + ''
        # Usage: restore-backup [snapshot]. By default it restores this host's latest complete
        # snapshot; a snapshot named explicitly can be from any host, but must be complete.
        if [ "''${1:-latest}" = latest ]; then
          selection=(--host "$(uname -n)" --tag "${cfg.tag},complete" latest)
        else
          selection=("$1")
        fi
        # restic applies tag filters only when it looks for the latest snapshot, so the snapshot's
        # tags are checked here.
        snapshot=$(restic snapshots --json "''${selection[@]}" | jq --raw-output '
          if length == 1 and (.[0].tags // [] | index("${cfg.tag}") and index("complete"))
          then .[0].id else empty end')
        if [ -z "$snapshot" ]; then
          fail "no complete snapshot of this server's data matches ''${1:-latest}"
        fi

        # The snapshot is restored somewhere else first, so that nothing is replaced unless the whole
        # snapshot could be read.
        scratch_db=""
        cleanup() {
          rm -rf ${restoring}
          if [ -n "$scratch_db" ]; then
            as_postgres dropdb --if-exists "$scratch_db"
          fi
        }
        trap cleanup EXIT
        rm -rf ${restoring}
        mkdir -m 0700 ${restoring}
        restic restore "$snapshot" --target ${restoring}
        for path in "''${paths[@]}"; do
          if [ ! -d "${restoring}${staging}/files$path" ]; then
            fail "snapshot $snapshot has no directory $path"
          fi
        done
        dumps=(${lib.escapeShellArgs (map postgresDump postgresDatabases)})
        for dump in "''${dumps[@]}"; do
          if [ ! -f "${restoring}$dump" ]; then
            fail "snapshot $snapshot has no $dump"
          fi
        done

        # Emptying a path would also empty any filesystem mounted inside it. A path which is itself
        # a mount point is fine: its contents are replaced in place.
        for path in "''${paths[@]}"; do
          mounted=$(findmnt --list --noheadings --output TARGET | awk -v p="$path" 'index($0, p "/") == 1')
          if [ -n "$mounted" ]; then
            fail "filesystems are mounted inside $path, so nothing was replaced: $mounted"
          fi
        done

        stop_units
        for path in "''${paths[@]}"; do
          mkdir -p "$path"
          find "$path" -mindepth 1 -delete
          cp --archive "${restoring}${staging}/files$path/." "$path/"
        done
      ''
      + lib.concatMapStrings (db: ''
        # The dump goes into a new database, which replaces the old one in a single transaction once
        # it's complete, so that nothing the old one has and the dump lacks survives, and an
        # interrupted restore leaves the old database in place.
        owner=$(psql_value --set=db=${lib.escapeShellArg db} <<'EOF'
        SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = :'db';
        EOF
        )
        if [ -z "$owner" ]; then
          fail "there's no database ${db} to replace"
        fi
        suffix="$(date +%s)_$$"
        # createdb fails if the name is taken, so the scratch database is always this run's own.
        as_postgres createdb --owner="$owner" ${lib.escapeShellArg db}_restoring_"$suffix"
        scratch_db=${lib.escapeShellArg db}_restoring_"$suffix"
        as_postgres pg_restore --single-transaction --exit-on-error \
          --dbname="$scratch_db" < ${lib.escapeShellArg "${restoring}${postgresDump db}"}
        as_postgres psql --no-psqlrc --set=ON_ERROR_STOP=1 --set=db=${lib.escapeShellArg db} \
          --set=scratch="$scratch_db" --set=old=${lib.escapeShellArg db}_replaced_"$suffix" <<'EOF'
        BEGIN;
        ALTER DATABASE :"db" RENAME TO :"old";
        ALTER DATABASE :"scratch" RENAME TO :"db";
        COMMIT;
        EOF
        scratch_db=""
        as_postgres dropdb ${lib.escapeShellArg db}_replaced_"$suffix"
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

    tag = lib.mkOption {
      type = lib.types.strMatching "[a-z0-9-]+";
      default = "server-data";
      description = lib.mdDoc ''
        The restic tag which marks this job's snapshots, so that a repository can also hold other
        snapshots, which this job neither prunes nor restores.
      '';
    };

    sources = lib.mkOption {
      default = {};
      description = lib.mdDoc "The data to back up, by service. Each service module declares its own.";
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          paths = lib.mkOption {
            type = lib.types.listOf (lib.types.strMatching "/.*[^/]");
            default = [];
            description = lib.mdDoc "Directories to back up. Restoring replaces the contents of each.";
          };
          postgresDatabases = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [];
            description = lib.mdDoc ''
              PostgreSQL databases on the host, backed up with pg_dump. Restoring replaces each with
              a new database, owned by the old one's owner. A database with settings or permissions
              of its own fails the backup, since restoring wouldn't bring them back.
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
        assertion = overlapping == [];
        message = "services.backups.sources: restoring empties each path, so none may contain another: ${
          lib.concatMapStringsSep ", " (pair: "${pair.a} and ${pair.b}") overlapping
        }";
      }
      {
        assertion = duplicates == [];
        message = "services.backups.sources: paths appear more than once: ${toString duplicates}";
      }
      {
        assertion = inWorkingDirectories == [];
        message = "services.backups.sources: paths overlap ${staging} or ${restoring}, where backups and restores work: ${toString inWorkingDirectories}";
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
