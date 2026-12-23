# Daily restic backups of the data which each service declares under services.backups.sources;
# `restore-backup`, which puts a snapshot's data back in place; and `backup-restic`, which runs
# restic on the repository, for instance to create it with `backup-restic init` before the first
# backup, or to list its snapshots.
#
# The repository, its password and any credentials its backend needs come from the secrets
# backup_repository (a restic repository string, such as s3:https://s3.example.com/bucket),
# backup_password and backup_environment (variable assignments, such as AWS_ACCESS_KEY_ID=...,
# which Bash reads). The repository must be on another machine.
#
# A backup stops the sources' units, copies their directories into a fresh staging directory and
# dumps their PostgreSQL databases, starts again the units which were running, and then backs up
# the staging directory. Every service's data is therefore captured at one moment, with nothing
# writing to it, at the cost of a few seconds' downtime. While the units are stopped, a file in
# /run keeps anything else from starting them. Every snapshot is tagged with `tag`, and only one
# which restic saved without error is also tagged `complete`; only those can be restored.
#
# Only the live server backs up (see services.deployment.stage). A new server's backup would go
# into the real repository: from a rehearsal, as noise; from a server which will replace the live
# one, perhaps as a snapshot of empty data under the server's hostname. So until a server is live,
# the backup and its timer are masked, and nothing can start them.
#
# A backup which finishes without error, its snapshot pruned and checked, records the moment it
# captured the data as the metric backup_last_success_timestamp_seconds, in a file which node
# exporter reads if it runs. Its age is how stale the newest good backup is.
#
# A restore unpacks the snapshot and restores each database dump into a new database before it
# stops anything, so that a snapshot which can't be restored here is refused with nothing changed.
# Once it starts replacing data, a file in /var/lib keeps the units from starting, and backups
# from running, until a restore finishes, even across reboots.
#
# `final-backup` takes the last backup of a server which is about to be replaced. It stops the
# backup timer, waits for any backup already running to finish, stops the sources' units, takes a
# backup of its own and prints the ID of its snapshot, leaving the units stopped so that nothing
# changes after it.
#
# The databases which a restore replaces are kept until a restore finishes, each named after the
# database it was. Restores which fail after replacing them keep only the first which each replaced:
# the data from before any of them. Each later one replaces only what an earlier one restored, which
# it drops.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.backups;
  live = config.services.deployment.stage == "live";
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
  postgresProperties = db: "${staging}/postgres/${db}.properties";
  postgresFiles = map postgresDump postgresDatabases ++ map postgresProperties postgresDatabases;
  snapshotPaths = map stagedPath paths ++ postgresFiles;
  # Exists while a backup or restore has the sources' units stopped; none of them can start then.
  inProgress = "/run/backups-in-progress";
  # The units which a backup or restore stopped and will start again, kept in case it's killed.
  stoppedUnits = "/run/backups-stopped-units";
  # Exists while a restore is replacing data, and after one which didn't finish.
  unfinishedRestore = "/var/lib/backup-restore-unfinished";
  # Node exporter's textfile collector reads the metrics here.
  metrics = "/var/lib/backup-metrics";
  # The invocation ID of the newest backup which finished without error, and its snapshot's ID.
  lastSnapshot = "/run/backup-last-snapshot";

  overlaps = a: b: a == b || lib.hasPrefix "${a}/" b || lib.hasPrefix "${b}/" a;
  # Restoring empties each path, so no path may contain another, appear twice, or contain or lie in
  # the directories where the scripts work.
  overlapping = lib.filter (pair: pair.a < pair.b && overlaps pair.a pair.b) (lib.cartesianProduct {
    a = paths;
    b = paths;
  });
  duplicates = lib.unique (lib.filter (path: lib.count (p: p == path) paths > 1) paths);
  inWorkingDirectories = lib.filter (path: overlaps path staging || overlaps path restoring || overlaps path unfinishedRestore || overlaps path metrics) paths;
  # A restore renames databases while connected to postgres, and creates them from template0. The
  # scripts' own databases are named backup_..., and any left over are dropped.
  reservedDatabases = lib.filter (db: lib.elem db ["postgres" "template0" "template1"] || lib.hasPrefix "backup_" db) postgresDatabases;

  secrets = config.services.json-secrets.secretsDir;
  postgres = config.services.postgresql.package;

  # The properties of a database which a restore can't set from a dump, and which the new database
  # must therefore share with the one backed up: its encoding, locale, connection limit, tablespace
  # and so on. The database's name, owner and permissions, and PostgreSQL's own bookkeeping, are
  # left out; any column which a later PostgreSQL adds is included.
  propertiesQuery = ''
    SELECT (to_jsonb(d) - ARRAY['oid', 'datname', 'datdba', 'datacl', 'datfrozenxid', 'datminmxid',
                                'dathasloginevt', 'datcollversion', 'dattablespace'])
           || jsonb_build_object('tablespace', t.spcname)
    FROM pg_database d JOIN pg_tablespace t ON t.oid = d.dattablespace WHERE d.datname = :'db';
  '';

  # restic, with the repository's credentials, which nothing else sees. A repository on this
  # server's own disks would be lost with them, and a restore could replace it with the older copy
  # of it in a snapshot, so the repository must have the prefix of a remote backend. (rclone's can
  # also name a local directory.)
  failFunction = ''
    fail() {
      echo "$(basename "$0"): $*" >&2
      exit 1
    }
  '';
  resticFunction = ''
    case "$(cat ${secrets}/backup_repository)" in
      azure:* | b2:* | gs:* | rest:* | s3:* | sftp:* | swift:*) ;;
      *) fail "the repository must be on another machine, with a prefix such as s3: or rest:" ;;
    esac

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
  '';

  # Shared by the backup and restore scripts: the lock which keeps them from interleaving, and the
  # checks and unit handling which both need.
  common =
    failFunction
    + ''
      exec 9>/run/backups.lock
      flock 9

      units=(${lib.escapeShellArgs units})
      running=()
      unstarted=()

      # Sets status to the unit's state and the type of its queued job, if any, such as
      # inactive/start. They're read at once, as they could change between reads. (systemctl show
      # gives only the job's ID.) When systemd restarts something which a unit is part of, the unit
      # is deactivating/restart while it stops, then inactive/start until it may start.
      read_status() {
        status=$(busctl --json=short call org.freedesktop.systemd1 /org/freedesktop/systemd1 \
          org.freedesktop.systemd1.Manager ListUnitsByNames as 1 "$1" \
          | jq --raw-output --exit-status '.data[0][0] | "\(.[3])/\(.[8])"')
      }

      # Whether a unit with that status is running, or will be if left alone. One which is stopping
      # by itself, with no job, may be about to be restarted, so counts; one told to stop doesn't.
      running_or_due() {
        case "$status" in
          active/* | activating/* | reloading/*) true ;;
          deactivating/stop) false ;;
          deactivating/* | */start | */restart) true ;;
          *) false ;;
        esac
      }

      # Whether a unit with that status, whose start has been tried, didn't start. If it's
      # activating, it's trying again.
      failed_to_start() {
        case "$status" in
          active/* | reloading/*) false ;;
          failed/*) true ;;
          *) running_or_due ;;
        esac
      }

      # Stops every unit, after noting which were running or due to, so that only those are started
      # again. The list is written before the units are fenced, so that a run which is killed leaves it.
      stop_units() {
        for unit in "''${units[@]}"; do
          read_status "$unit"
          if running_or_due; then
            running+=("$unit")
          fi
        done
        : > ${stoppedUnits}
        if [ ''${#running[@]} -gt 0 ]; then
          printf '%s\n' "''${running[@]}" > ${stoppedUnits}
        fi
        touch ${inProgress}
        if [ ''${#units[@]} -eq 0 ]; then
          return
        fi
        systemctl stop "''${units[@]}"
        for unit in "''${units[@]}"; do
          state=$(systemctl show --property=ActiveState --value "$unit")
          if [ "$state" != inactive ] && [ "$state" != failed ]; then
            fail "$unit is $state after being stopped"
          fi
        done
      }

      # Starts the units which were running. One which won't start mustn't keep the others stopped,
      # lose the work which stopped it, nor stay on the list for the next run to start before
      # anything else, so it's noted, for report_unstarted to fail the script once that work is
      # done. They're started together, so that systemd orders them. A oneshot which started is
      # inactive again, so what didn't start is what failed or is still trying. If nothing is,
      # systemd may never have taken the request, and only the list would start those units again,
      # so the script fails there and leaves it.
      start_units() {
        rm -f ${inProgress}
        if [ ''${#running[@]} -gt 0 ] && ! systemctl start "''${running[@]}"; then
          for unit in "''${running[@]}"; do
            read_status "$unit"
            if failed_to_start; then
              unstarted+=("$unit")
            fi
          done
          if [ ''${#unstarted[@]} -eq 0 ]; then
            fail "systemctl couldn't start all of ''${running[*]}, but none has failed; the next run will try again"
          fi
        fi
        rm -f ${stoppedUnits}
      }

      report_unstarted() {
        if [ ''${#unstarted[@]} -gt 0 ]; then
          fail "these didn't start again: ''${unstarted[*]}"
        fi
      }

      # A run which was killed while the units were stopped left a list of those to start again.
      # Unless a restore had started replacing their data, they're started before anything else
      # which could fail; any which won't start are reported when this run has done its work.
      if [ -e ${stoppedUnits} ]; then
        mapfile -t running < ${stoppedUnits}
      fi
      if [ ! -e ${unfinishedRestore} ]; then
        start_units
        running=()
      fi
    ''
    + resticFunction
    + lib.optionalString usesPostgres ''
      as_postgres() {
        runuser -u postgres -- env -i PATH=${postgres}/bin "$@"
      }

      psql_value() {
        as_postgres psql --no-psqlrc --tuples-only --no-align --set=ON_ERROR_STOP=1 "$@"
      }

      # Drops the databases whose names match the regular expression $1.
      drop_matching() {
        leftovers=$(psql_value --set=pattern="$1" <<'EOF'
      SELECT datname FROM pg_database WHERE datname ~ :'pattern';
      EOF
        )
        for db in $leftovers; do
          as_postgres dropdb "$db"
        done
      }

      # Drops the databases which earlier runs may have left, whose names are $1 followed by the
      # numbers which those runs added.
      drop_leftovers() {
        drop_matching "^$1[0-9]+(_[0-9]+)*$"
      }
    ''
    + ''
      paths=(${lib.escapeShellArgs paths})

      # Each path must be its own canonical name, so that no symlink makes it alias another
      # directory, or hides a filesystem mounted inside it from the check before restoring.
      check_paths() {
        for path in "''${paths[@]}"; do
          if [ "$(realpath --canonicalize-missing "$path")" != "$path" ]; then
            fail "$path isn't a canonical path"
          fi
        done
      }
      check_paths
    '';

  runtimeInputs = [pkgs.coreutils pkgs.findutils pkgs.gawk pkgs.util-linux pkgs.systemd pkgs.jq] ++ lib.optional usesPostgres postgres;

  # The names of a restore's new databases, from the restore's $suffix and the database's position;
  # of the old ones which they replace, from the database's name alone, so that there's only ever one
  # for each; and of those which they replace when that name is taken, which the restore drops.
  newDatabase = i: "backup_restoring_\${suffix}_${toString i}";
  oldDatabase = db: "backup_replaced_${db}";
  discardedDatabase = i: "backup_discarded_\${suffix}_${toString i}";
  # PostgreSQL truncates longer names, which could then collide.
  longDatabaseNames = lib.filter (db: lib.stringLength (oldDatabase db) > 63) postgresDatabases;

  backupRestic = pkgs.writeShellApplication {
    name = "backup-restic";
    runtimeInputs = [pkgs.coreutils];
    text =
      failFunction
      + resticFunction
      + ''
        restic "$@"
      '';
  };

  backup = pkgs.writeShellApplication {
    name = "backup-data";
    inherit runtimeInputs;
    text =
      common
      + ''
        if [ -e ${unfinishedRestore} ]; then
          fail "a restore didn't finish, so the data may be partly replaced; run restore-backup"
        fi

        # final-backup knows the run which it started by the ID which systemd gives it.
        invocation=''${INVOCATION_ID:-}
        if [ -z "$invocation" ]; then
          fail "run the backup with systemctl start backup-data.service"
        fi

        # The repository is never created here, so that one which has gone missing isn't replaced
        # by an empty one.
        if ! restic cat config --no-lock > /dev/null; then
          fail "can't read the repository; if it's new, create it with backup-restic init"
        fi

        for path in "''${paths[@]}"; do
          if [ ! -d "$path" ]; then
            fail "$path isn't a directory"
          fi
        done
      ''
      + lib.optionalString usesPostgres ''
        # A restore puts each dump in a new database made from template0, so a database must have
        # the properties which such a database has.
        drop_leftovers backup_probe_
        as_postgres createdb --template=template0 "backup_probe_$$"
        restorable=$(psql_value --set=db="backup_probe_$$" <<'EOF'
        ${propertiesQuery}
        EOF
        )
        as_postgres dropdb "backup_probe_$$"
      ''
      + lib.concatMapStrings (db: ''
        # A dump restored into a new database brings back the database's contents, but not what's
        # set on the database itself.
        plain=$(psql_value --set=db=${db} <<'EOF'
        SELECT d.datacl IS NULL
          AND NOT EXISTS (SELECT FROM pg_db_role_setting s WHERE s.setdatabase = d.oid)
          AND NOT EXISTS (SELECT FROM pg_shdescription c WHERE c.objoid = d.oid AND c.classoid = 'pg_database'::regclass)
          AND NOT EXISTS (SELECT FROM pg_shseclabel l WHERE l.objoid = d.oid AND l.classoid = 'pg_database'::regclass)
        FROM pg_database d WHERE d.datname = :'db';
        EOF
        )
        if [ "$plain" != t ]; then
          fail "database ${db} doesn't exist, or has settings, permissions, a comment or security labels of its own, which restoring wouldn't bring back"
        fi
        properties=$(psql_value --set=db=${db} <<'EOF'
        ${propertiesQuery}
        EOF
        )
        if [ "$properties" != "$restorable" ]; then
          fail "database ${db} has the properties $properties, but restoring it would give $restorable"
        fi
      '')
      postgresDatabases
      + ''
        rm -rf ${staging}
        mkdir -m 0700 ${staging}
        mkdir ${staging}/files ${staging}/postgres
        # A failed copy may have filled the disk, which the services need before they start.
        recover() {
          rm -rf ${staging} || true
          start_units
        }
        trap recover EXIT
        stop_units
        captured=$(date +%s)
        for path in "''${paths[@]}"; do
          mkdir -p "${staging}/files$path"
          cp --archive "$path/." "${staging}/files$path/"
        done
      ''
      + lib.concatMapStrings (db: ''
        # The services are stopped, so the dump mustn't wait long for anything else's locks.
        as_postgres pg_dump --format=custom --lock-wait-timeout=60s ${db} > ${postgresDump db}
        psql_value --set=db=${db} > ${postgresProperties db} <<'EOF'
        ${propertiesQuery}
        EOF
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
        # Tagging a snapshot gives it a new ID, and restic records the old one as its original.
        complete=$(restic snapshots --json --tag ${cfg.tag},complete | jq --raw-output --arg original "$snapshot" '
          [.[] | select(.original == $original) | .id] | if length == 1 then .[0] else empty end')
        if [ -z "$complete" ]; then
          fail "can't find snapshot $snapshot once tagged complete"
        fi

        # Only this job's snapshots are pruned. Complete and incomplete ones are kept separately, so
        # that incomplete ones can't count towards keeping a day, week or month.
        restic forget --tag ${cfg.tag} --group-by host,paths,tags \
          --keep-daily 7 --keep-weekly 5 --keep-monthly 12 --prune
        restic check --read-data-subset=10%

        # The snapshot is kept, but a backup which left a service stopped didn't succeed, so it's
        # neither reported as the latest success nor recorded for final-backup.
        report_unstarted

        # Node exporter reads only files ending in .prom, so it never sees a partly written one.
        cat > ${metrics}/backups.prom.new <<EOF
        # HELP backup_last_success_timestamp_seconds When the newest backup which finished without error captured the data.
        # TYPE backup_last_success_timestamp_seconds gauge
        backup_last_success_timestamp_seconds $captured
        EOF
        # Node exporter runs as another user.
        chmod 0644 ${metrics}/backups.prom.new
        mv ${metrics}/backups.prom.new ${metrics}/backups.prom

        jq --null-input --arg invocation "$invocation" --arg snapshot "$complete" '{$invocation, $snapshot}' \
          > ${lastSnapshot}.new
        mv ${lastSnapshot}.new ${lastSnapshot}
      '';
  };

  finalBackup = pkgs.writeShellApplication {
    name = "final-backup";
    runtimeInputs = [pkgs.coreutils pkgs.systemd pkgs.jq];
    text =
      failFunction
      + ''
        if [ $# -gt 0 ]; then
          fail "usage: final-backup"
        fi
        units=(${lib.escapeShellArgs units})

        check_stopped() {
          for unit in "''${units[@]}"; do
            state=$(systemctl show --property=ActiveState --value "$unit")
            if [ "$state" != inactive ] && [ "$state" != failed ]; then
              fail "$unit is $state"
            fi
          done
        }

        systemctl stop backup-data.timer
        # A backup already running may have captured the data before the latest writes and started
        # the units again, and starting the backup while it runs would only wait for it, not take
        # another. A oneshot service is activating while it runs, which systemctl is-active doesn't
        # count, and one which the timer started may still be queued.
        waiting=""
        while [ -n "$(systemctl list-jobs --no-legend backup-data.service)" ] \
          || [ "$(systemctl show --property=ActiveState --value backup-data.service)" = activating ]; do
          if [ -z "$waiting" ]; then
            echo "waiting for the backup already running to finish" >&2
            waiting=1
          fi
          sleep 1
        done

        if [ ''${#units[@]} -gt 0 ]; then
          systemctl stop "''${units[@]}"
        fi
        check_stopped

        before=$(systemctl show --property=InvocationID --value backup-data.service)
        if ! systemctl start backup-data.service; then
          fail "the backup failed; see journalctl --unit=backup-data.service"
        fi
        after=$(systemctl show --property=InvocationID --value backup-data.service)
        if [ "$after" = "$before" ]; then
          fail "the backup which finished was one already running, not a new one"
        fi
        snapshot=$(jq --raw-output --arg invocation "$after" 'select(.invocation == $invocation) | .snapshot' ${lastSnapshot})
        if [ -z "$snapshot" ]; then
          fail "the backup didn't record its snapshot"
        fi
        check_stopped

        echo "The units are stopped, and the snapshot printed below has their data. To go back," \
          "run: systemctl start backup-data.timer ${toString units}" >&2
        echo "$snapshot"
      '';
  };

  restore = pkgs.writeShellApplication {
    name = "restore-backup";
    inherit runtimeInputs;
    text =
      common
      + ''
        usage="usage: restore-backup [latest | snapshot ID]"
        if [ $# -gt 1 ]; then
          fail "$usage"
        fi
        # By default this host's latest complete snapshot is restored; a snapshot named explicitly
        # can be from any host, but must be complete.
        target=''${1:-latest}
        if [ "$target" = latest ]; then
          filters=(--host "$(uname -n)" --tag "${cfg.tag},complete" ${lib.concatMapStringsSep " " (path: "--path ${lib.escapeShellArg path}") snapshotPaths})
          # restic fails, rather than listing nothing, when there's no latest snapshot.
          if [ "$(restic snapshots --json "''${filters[@]}" | jq length)" -eq 0 ]; then
            fail "no complete snapshot of this server's data matches latest"
          fi
          selection=("''${filters[@]}" latest)
        elif [[ "$target" =~ ^[0-9a-f]{8,64}$ ]]; then
          selection=("$target")
        else
          fail "$usage"
        fi
        # restic ignores filters when given a snapshot's ID, so the tags are checked here, and the
        # paths too: restoring a snapshot of other paths could empty a directory and put back only
        # part of it.
        snapshot=$(restic snapshots --json "''${selection[@]}" | jq --raw-output --argjson paths ${lib.escapeShellArg (builtins.toJSON snapshotPaths)} '
          if length == 1 and (.[0].tags // [] | index("${cfg.tag}") and index("complete"))
            and (.[0].paths | sort) == ($paths | sort)
          then .[0].id else empty end')
        if [ -z "$snapshot" ]; then
          fail "no complete snapshot of this server's data, with its paths as configured now, matches $target"
        fi

        # After a restore which didn't finish, no unit is running, but all of them should be once
        # this one has, apart from any which are masked.
        resuming=""
        if [ -e ${unfinishedRestore} ]; then
          resuming=1
        fi

        # Emptying a path would also empty any filesystem mounted inside it. A path which is itself
        # a mount point is fine: its contents are replaced in place.
        check_mounts() {
          for path in "''${paths[@]}"; do
            mounted=$(findmnt --list --noheadings --output TARGET | awk -v p="$path" 'index($0, p "/") == 1')
            if [ -n "$mounted" ]; then
              fail "filesystems are mounted inside $path, so nothing was replaced: $mounted"
            fi
          done
        }

        # The snapshot is unpacked somewhere else, and its dumps restored into new databases, before
        # anything is stopped or replaced. Until data is replaced, a failure starts the units again.
        new_databases=()
        cleanup() {
          rm -rf ${restoring} || true
          for db in "''${new_databases[@]}"; do
            as_postgres dropdb --if-exists "$db" || true
          done
          if [ -e ${unfinishedRestore} ]; then
            echo "$(basename "$0"): the services' data may be partly replaced, and they can't" \
              "start until restore-backup succeeds" >&2
          else
            start_units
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
        files=(${lib.escapeShellArgs postgresFiles})
        for file in "''${files[@]}"; do
          if [ ! -f "${restoring}$file" ]; then
            fail "snapshot $snapshot has no $file"
          fi
        done

        check_mounts
      ''
      + lib.optionalString usesPostgres ''
        # The new databases' names come from this run alone, and createdb fails if one is taken.
        # They're made from template0, which nothing adds to, so that they have only what the
        # dumps have. Any which a killed restore left are dropped, as are any which it was about to
        # drop because they only held what an earlier restore restored.
        drop_leftovers backup_restoring_
        drop_leftovers backup_discarded_
        # A database which a restore kept matters only while that restore is unfinished. Without an
        # unfinished restore, any left is stale, from a restore killed after it finished but before it
        # dropped it, and older than the data since.
        if [ -z "$resuming" ]; then
          drop_matching '^backup_replaced_'
        fi
        suffix="$(date +%s)_$$"
      ''
      + lib.concatImapStrings (i: db: ''
        owner=$(psql_value --set=db=${db} <<'EOF'
        SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = :'db';
        EOF
        )
        if [ -z "$owner" ]; then
          fail "there's no database ${db} to replace"
        fi
        as_postgres createdb --template=template0 --owner="$owner" "${newDatabase i}"
        new_databases+=("${newDatabase i}")
        as_postgres pg_restore --single-transaction --exit-on-error \
          --dbname="${newDatabase i}" < ${restoring}${postgresDump db}
        properties=$(psql_value --set=db="${newDatabase i}" <<'EOF'
        ${propertiesQuery}
        EOF
        )
        expected=$(cat ${restoring}${postgresProperties db})
        if [ "$properties" != "$expected" ]; then
          fail "database ${db} was backed up with the properties $expected, but would be restored with $properties"
        fi
      '')
      postgresDatabases
      + ''
        stop_units
        # A masked unit is one which the configuration says mustn't run, as a rehearsal masks those
        # which would act elsewhere, so it isn't started even then.
        if [ -n "$resuming" ]; then
          running=()
          for unit in "''${units[@]}"; do
            if [ "$(systemctl show --property=LoadState --value "$unit")" != masked ]; then
              running+=("$unit")
            fi
          done
        fi
        # Something may have been mounted, or a path replaced by a symlink, since the checks before.
        check_paths
        check_mounts
        # The mark must be on disk before anything is replaced.
        touch ${unfinishedRestore}
        sync ${unfinishedRestore} ${dirOf unfinishedRestore}
      ''
      + lib.optionalString usesPostgres ''
        # The new databases replace the old ones in a single transaction, before any file is
        # replaced, so that if any old database is still in use, nothing is replaced. An old database
        # is kept under a name of its own, unless an earlier restore which didn't finish kept one
        # there already, from before it replaced anything; then this one holds only what that restore
        # restored, and is dropped once the transaction commits.
        if ! as_postgres psql --no-psqlrc --set=ON_ERROR_STOP=1 ${lib.concatImapStringsSep " " (i: db: "--set=db${toString i}=${db} --set=new${toString i}=\"${newDatabase i}\" --set=old${toString i}=\"${oldDatabase db}\" --set=discarded${toString i}=\"${discardedDatabase i}\"")
          postgresDatabases} <<'EOF'
        BEGIN;
        ${lib.concatImapStrings (i: _: ''
            SELECT EXISTS (SELECT FROM pg_database WHERE datname = :'old${toString i}') AS kept${toString i} \gset
            \if :kept${toString i}
              ALTER DATABASE :"db${toString i}" RENAME TO :"discarded${toString i}";
            \else
              ALTER DATABASE :"db${toString i}" RENAME TO :"old${toString i}";
            \endif
            ALTER DATABASE :"new${toString i}" RENAME TO :"db${toString i}";
          '')
          postgresDatabases}
        COMMIT;
        EOF
        then
          # psql can fail after the transaction commits, so the mark is removed only if every new
          # database still has its new name. After a restore which didn't finish, the files may
          # still be partly replaced, and the mark stays.
          unrenamed=$(psql_value --command="SELECT count(*) FROM pg_database WHERE datname IN (${
          lib.concatImapStringsSep ", " (i: _: "'${newDatabase i}'") postgresDatabases
        })") || unrenamed=""
          if [ -z "$resuming" ] && [ "$unrenamed" = ${toString (lib.length postgresDatabases)} ]; then
            rm ${unfinishedRestore}
          fi
          fail "couldn't replace the databases, so no file was replaced"
        fi
        new_databases=()
        drop_leftovers backup_discarded_
      ''
      + ''
        for path in "''${paths[@]}"; do
          mkdir -p "$path"
          find "$path" -xdev -mindepth 1 -delete
          cp --archive "${restoring}${staging}/files$path/." "$path/"
        done
        # The restored data must be on disk before the mark goes.
        sync
        rm ${unfinishedRestore}
        sync ${dirOf unfinishedRestore}
        start_units
      ''
      + lib.optionalString usesPostgres ''
        # The old databases, including any which earlier restores replaced but didn't drop.
        drop_matching '^backup_replaced_'
      ''
      + ''
        report_unstarted
      '';
  };
in {
  imports = [../deployment/deployment.nix];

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
            # The names also name files, and appear unquoted in the scripts.
            type = lib.types.listOf (lib.types.strMatching "[a-z_][a-z0-9_]*");
            default = [];
            description = lib.mdDoc ''
              PostgreSQL databases on the host, backed up with pg_dump. Restoring replaces each with
              a new database, owned by the old one's owner. A database with settings or permissions
              of its own fails the backup, since restoring wouldn't bring them back, and a restore
              is refused if the new database's encoding, locale or other properties would differ.
            '';
          };
          units = lib.mkOption {
            type = lib.types.listOf (lib.types.strMatching ".+\\.service");
            default = [];
            description = lib.mdDoc ''
              The units which write this data, which are stopped while it's copied for a backup and
              while it's restored, and which can't be started in the meantime.
            '';
          };
        };
      });
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = snapshotPaths != [];
        message = "services.backups: no source declares any paths or PostgreSQL databases to back up";
      }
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
        message = "services.backups.sources: paths overlap ${staging}, ${restoring}, ${unfinishedRestore} or ${metrics}, where backups and restores work: ${toString inWorkingDirectories}";
      }
      {
        assertion = longDatabaseNames == [];
        message = "services.backups.sources: a restore keeps a replaced database as backup_replaced_<name>, which must fit PostgreSQL's 63 bytes: ${toString longDatabaseNames}";
      }
      {
        assertion = reservedDatabases == [];
        message = "services.backups.sources: PostgreSQL's own databases, and those named backup_..., can't be restored: ${toString reservedDatabases}";
      }
      {
        assertion = cfg.tag != "complete";
        message = "services.backups.tag: complete marks the snapshots which restic saved without error";
      }
    ];

    systemd.services =
      lib.genAttrs (map (lib.removeSuffix ".service") units) (_: {
        unitConfig.AssertPathExists = ["!${inProgress}" "!${unfinishedRestore}"];
      })
      // {
        backup-data = {
          description = "Back up the services' data with restic";
          # A backup which the timer catches up on at boot waits for the units to start, so that it
          # doesn't find them stopped and leave them so. Being after them doesn't start them.
          after = ["json-secrets.service" "network-online.target"] ++ lib.optional usesPostgres "postgresql.target" ++ units;
          wants = ["json-secrets.service" "network-online.target"] ++ lib.optional usesPostgres "postgresql.target";
          enable = live;
          # A deploy which changes the backup shouldn't run one.
          restartIfChanged = false;
          serviceConfig = {
            Type = "oneshot";
            ExecStart = lib.getExe backup;
            CacheDirectory = "restic";
            CacheDirectoryMode = "0700";
          };
        };
      };

    systemd.timers.backup-data = {
      enable = live;
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = "daily";
        RandomizedDelaySec = "1h";
        Persistent = true;
      };
    };

    # Before the first backup, so that node exporter finds the directory.
    systemd.tmpfiles.rules = ["d ${metrics} 0755 root root -"];
    services.prometheus.exporters.node.extraFlags = ["--collector.textfile.directory=${metrics}"];

    # final-backup takes the live server's last backup; elsewhere it would stop the services and
    # then find the backup masked.
    environment.systemPackages = [restore backupRestic] ++ lib.optional live finalBackup;
  };
}
