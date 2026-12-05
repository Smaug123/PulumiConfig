# Daily restic backups of the data which each service declares under services.backups.sources, and
# `restore-backup`, which puts a snapshot's data back in place.
#
# The repository, its password and any credentials its backend needs come from the secrets
# backup_repository (a restic repository string, such as s3:https://s3.example.com/bucket),
# backup_password and backup_environment (an environment file, such as AWS_ACCESS_KEY_ID=...).
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.backups;
  sources = lib.attrValues cfg.sources;
  paths = lib.concatMap (s: s.paths) sources;
  sqliteDatabases = lib.concatMap (s: s.sqliteDatabases) sources;
  postgresDatabases = lib.concatMap (s: s.postgresDatabases) sources;
  units = lib.unique (lib.concatMap (s: s.units) sources);

  # Consistent copies of the databases, made just before each backup and backed up with the rest.
  staging = "/var/lib/backup-staging";
  sqliteCopy = db: "${staging}/sqlite${db}";
  postgresDump = db: "${staging}/postgres/${db}.dump";

  # Restoring replaces each path whole, so no path may contain another.
  nested = lib.filter (pair: pair.a != pair.b && lib.hasPrefix "${pair.b}/" pair.a) (lib.cartesianProduct {
    a = paths;
    b = paths;
  });

  secrets = config.services.json-secrets.secretsDir;
  resticEnvironment = {
    RESTIC_REPOSITORY_FILE = "${secrets}/backup_repository";
    RESTIC_PASSWORD_FILE = "${secrets}/backup_password";
  };
  environmentFile = "${secrets}/backup_environment";

  prepare = pkgs.writeShellApplication {
    name = "backup-prepare";
    runtimeInputs = [pkgs.coreutils pkgs.sqlite pkgs.util-linux config.services.postgresql.package];
    text =
      ''
        rm -rf ${staging}
        mkdir -m 0700 ${staging}
        mkdir ${staging}/postgres
      ''
      + lib.concatMapStrings (db: ''
        mkdir -p "$(dirname ${lib.escapeShellArg (sqliteCopy db)})"
        sqlite3 ${lib.escapeShellArg db} ".backup '${sqliteCopy db}'"
        # Restoring puts the copy in the database's place, so it needs the database's owner and mode.
        chown --reference=${lib.escapeShellArg db} ${lib.escapeShellArg (sqliteCopy db)}
        chmod --reference=${lib.escapeShellArg db} ${lib.escapeShellArg (sqliteCopy db)}
      '')
      sqliteDatabases
      + lib.concatMapStrings (db: ''
        runuser -u postgres -- pg_dump --format=custom ${lib.escapeShellArg db} > ${lib.escapeShellArg (postgresDump db)}
      '')
      postgresDatabases;
  };

  restore = pkgs.writeShellApplication {
    name = "restore-backup";
    runtimeInputs = [cfg.package pkgs.coreutils pkgs.util-linux pkgs.systemd config.services.postgresql.package];
    text =
      ''
        # Usage: restore-backup [snapshot], restoring the latest snapshot by default.
        snapshot=''${1:-latest}

        set -a
        # shellcheck disable=SC1091
        source ${environmentFile}
        set +a
        ${lib.concatStrings (lib.mapAttrsToList (name: value: "export ${name}=${lib.escapeShellArg value}\n") resticEnvironment)}

        # The snapshot is restored somewhere else first, so that nothing is replaced unless the whole
        # snapshot could be read.
        work=$(mktemp -d /var/lib/restore-backup.XXXXXX)
        trap 'rm -rf "$work"' EXIT
        restic restore "$snapshot" --target "$work"
        for path in ${lib.escapeShellArgs (paths ++ map sqliteCopy sqliteDatabases ++ map postgresDump postgresDatabases)}; do
          if [ ! -e "$work$path" ]; then
            echo "restore-backup: snapshot $snapshot has no $path" >&2
            exit 1
          fi
        done

        systemctl stop ${lib.escapeShellArgs units}
        # A unit which something else wants can be started again as soon as it stops, and would then
        # use its data while it's replaced.
        for unit in ${lib.escapeShellArgs units}; do
          state=$(systemctl show --property=ActiveState --value "$unit")
          if [ "$state" != inactive ] && [ "$state" != failed ]; then
            echo "restore-backup: $unit is $state after being stopped, so nothing was replaced" >&2
            exit 1
          fi
        done
      ''
      + lib.concatMapStrings (path: ''
        rm -rf ${lib.escapeShellArg path}
        mkdir -p "$(dirname ${lib.escapeShellArg path})"
        mv "$work"${lib.escapeShellArg path} ${lib.escapeShellArg path}
      '')
      paths
      + lib.concatMapStrings (db: ''
        rm -f ${lib.escapeShellArgs (map (suffix: db + suffix) ["-wal" "-shm" "-journal"])}
        mv "$work"${lib.escapeShellArg (sqliteCopy db)} ${lib.escapeShellArg db}
      '')
      sqliteDatabases
      + lib.concatMapStrings (db: ''
        runuser -u postgres -- pg_restore --clean --if-exists --single-transaction --exit-on-error \
          --dbname=${lib.escapeShellArg db} < "$work"${lib.escapeShellArg (postgresDump db)}
      '')
      postgresDatabases
      + ''
        systemctl start ${lib.escapeShellArgs units}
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
            description = lib.mdDoc "Directories and files to back up. Restoring replaces each whole.";
          };
          exclude = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [];
            description = lib.mdDoc "restic exclude patterns for files under `paths` which needn't be kept.";
          };
          sqliteDatabases = lib.mkOption {
            type = lib.types.listOf (lib.types.strMatching "/.*[^/]");
            default = [];
            description = lib.mdDoc ''
              SQLite databases, each under one of `paths`. Each is backed up as a copy made with
              SQLite's online backup, since copying the file while it's written can catch it half
              changed, and restoring puts that copy in its place.
            '';
          };
          postgresDatabases = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [];
            description = lib.mdDoc "PostgreSQL databases on the host, backed up with pg_dump and restored with pg_restore.";
          };
          units = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [];
            description = lib.mdDoc ''
              The units which use this data, which restoring stops while it replaces the data, and any
              units which would start them again in the meantime.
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
        assertion = lib.all (db: lib.any (path: lib.hasPrefix "${path}/" db) paths) sqliteDatabases;
        message = "services.backups.sources: every SQLite database must be under one of the paths";
      }
    ];

    services.restic.backups.data = {
      inherit (cfg) package;
      repositoryFile = resticEnvironment.RESTIC_REPOSITORY_FILE;
      passwordFile = resticEnvironment.RESTIC_PASSWORD_FILE;
      inherit environmentFile;
      # restic creates the repository only if it finds none there, not if it can't reach it.
      initialize = true;
      paths = paths ++ [staging];
      # The databases' own files would be copied mid-write; their staged copies are backed up instead.
      exclude =
        lib.concatMap (s: s.exclude) sources
        ++ lib.concatMap (db: map (suffix: db + suffix) ["" "-wal" "-shm" "-journal"]) sqliteDatabases;
      backupPrepareCommand = lib.getExe prepare;
      backupCleanupCommand = "rm -rf ${staging}";
      pruneOpts = ["--keep-daily 7" "--keep-weekly 5" "--keep-monthly 12"];
      runCheck = true;
      checkOpts = ["--read-data-subset=10%"];
      timerConfig = {
        OnCalendar = "daily";
        RandomizedDelaySec = "1h";
        Persistent = true;
      };
    };

    systemd.services.restic-backups-data = {
      after = ["json-secrets.service"];
      wants = ["json-secrets.service"];
    };

    environment.systemPackages = [restore];
  };
}
