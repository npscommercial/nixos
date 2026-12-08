# Apps that migrate their database on start (Nextcloud, Twenty, EspoCRM) can't
# run an older version against the data a newer one has migrated. A failed
# deployment health check rolls the whole host back, so a deploy that upgrades
# one of them and fails an unrelated check would otherwise leave the old version
# on the new schema. Each app gets a guard unit that runs before it starts and
# compares the version about to start with the version its data was last used
# with:
#   - same version: nothing to do;
#   - newer: save a snapshot of the data first, then let the upgrade go ahead;
#   - older, and the newest snapshot is from that version and fresh enough to be
#     a deployment rollback: restore it, then start;
#   - older otherwise: refuse to start, leaving the data as it is.
{lib, ...}: let
  mkGuard = pkgs:
    pkgs.writeTextFile {
      name = "upgrade-guard";
      executable = true;
      text = ''
        #!${pkgs.runtimeShell}
        set -euo pipefail
        PATH=${lib.makeBinPath [pkgs.coreutils pkgs.findutils]}:$PATH

        name="$1"
        version="$2"
        state="$3"
        snapshots="$4"
        max_age="$5"
        keep="$6"
        backup="$7"
        restore="$8"

        log() {
          echo "$name upgrade guard: $*" >&2
        }

        record() {
          mkdir -p "$(dirname "$state")"
          printf '%s\n' "$1" > "$state.new"
          mv "$state.new" "$state"
        }

        # Snapshot names start with a UTC timestamp, so they sort by age.
        newest_snapshot() {
          find "$snapshots" -mindepth 1 -maxdepth 1 -type d ! -name '*.partial' -printf '%f\n' 2>/dev/null \
            | sort | tail -n 1
        }

        if [ ! -s "$state" ]; then
          log "recording $version as the version in use"
          record "$version"
          exit 0
        fi

        previous="$(head -n 1 "$state")"
        if [ "$previous" = "$version" ]; then
          exit 0
        fi

        mkdir -p "$snapshots"
        chmod 0700 "$snapshots"

        if [ "$(printf '%s\n%s\n' "$previous" "$version" | sort -V | tail -n 1)" = "$version" ]; then
          snapshot="$snapshots/$(date -u +%Y%m%dT%H%M%SZ)-$previous"
          log "upgrading from $previous to $version; saving a snapshot to $snapshot first"
          rm -rf "$snapshot.partial"
          mkdir -m 0700 "$snapshot.partial"
          "$backup" "$snapshot.partial"
          printf '%s\n' "$previous" > "$snapshot.partial/version"
          mv "$snapshot.partial" "$snapshot"
          record "$version"

          find "$snapshots" -mindepth 1 -maxdepth 1 -type d -name '*.partial' -exec rm -rf {} +
          find "$snapshots" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' \
            | sort -r | tail -n +"$((keep + 1))" \
            | while IFS= read -r old; do
              log "removing old snapshot $old"
              rm -rf "''${snapshots:?}/$old"
            done
          exit 0
        fi

        latest="$(newest_snapshot)"
        if [ -n "$latest" ] && [ "$(head -n 1 "$snapshots/$latest/version")" = "$version" ]; then
          age=$(($(date +%s) - $(stat -c %Y "$snapshots/$latest/version")))
          if [ "$age" -le "$max_age" ]; then
            log "rolled back from $previous to $version; restoring $snapshots/$latest, saved $((age / 60)) minutes ago"
            "$restore" "$snapshots/$latest"
            record "$version"
            log "restored $snapshots/$latest"
            exit 0
          fi
        fi

        log "the data was last used by $previous, which is newer than $version"
        log "not starting $version against it. Deploy $previous again, or restore one of the snapshots in $snapshots by hand:"
        log "  $restore <snapshot> && echo $version > $state"
        exit 1
      '';
      checkPhase = ''
        ${pkgs.bash}/bin/bash -n "$target"
        ${lib.getExe pkgs.shellcheck} -s bash "$target"
      '';
    };
in {
  den.default.nixos = {
    config,
    pkgs,
    ...
  }: let
    guard = mkGuard pkgs;
    cfg = config.nps.upgradeGuard;
  in {
    options.nps.upgradeGuard = lib.mkOption {
      description = "Apps whose data must be saved before an upgrade and restored on a rollback.";
      default = {};
      type = lib.types.attrsOf (lib.types.submodule ({name, ...}: {
        options = {
          version = lib.mkOption {
            type = lib.types.str;
            description = "The version about to start. Compared with `sort -V`.";
          };
          services = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            description = "Units that run the app. They start only after the guard succeeds.";
          };
          needs = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [];
            description = "Units the backup and restore need running, such as the database.";
          };
          path = lib.mkOption {
            type = lib.types.listOf lib.types.package;
            default = [];
          };
          backup = lib.mkOption {
            type = lib.types.lines;
            description = "Saves the app's data into the empty directory $1.";
          };
          restore = lib.mkOption {
            type = lib.types.lines;
            description = "Puts the app's data back from the snapshot directory $1.";
          };
          snapshots = lib.mkOption {
            type = lib.types.str;
            default = "/var/backup/${name}/pre-upgrade";
          };
          keep = lib.mkOption {
            type = lib.types.ints.positive;
            default = 3;
            description = "Snapshots to keep.";
          };
          # A Cachix rollback follows activation within the health deadline,
          # well inside an hour. An older snapshot means someone chose an older
          # generation by hand, and restoring it could lose real work.
          maxRestoreAge = lib.mkOption {
            type = lib.types.ints.positive;
            default = 3600;
            description = "Seconds after which a snapshot is too old to restore automatically.";
          };
        };
      }));
    };

    config.systemd.services = lib.mapAttrs' (name: app: let
      script = kind: text:
        pkgs.writeShellScript "${name}-${kind}" ''
          set -euo pipefail
          ${text}
        '';
    in
      lib.nameValuePair "${name}-upgrade-guard" {
        description = "Save or restore ${name}'s data when its version changes";
        requiredBy = app.services;
        before = app.services;
        requires = app.needs;
        after = app.needs;
        unitConfig.RequiresMountsFor = [app.snapshots];
        inherit (app) path;
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "upgrade-guard";
          TimeoutStartSec = "30min";
          ExecStart = lib.escapeShellArgs [
            guard
            name
            app.version
            "/var/lib/upgrade-guard/${name}"
            app.snapshots
            (toString app.maxRestoreAge)
            (toString app.keep)
            (script "backup" app.backup)
            (script "restore" app.restore)
          ];
        };
      })
    cfg;
  };

  perSystem = {pkgs, ...}: let
    guard = mkGuard pkgs;
    fakeData = pkgs.writeShellScript "fake-data" ''
      set -eu
      case "$1" in
        backup) cp "$DATA" "$2/data" ;;
        restore) cp "$2/data" "$DATA" ;;
      esac
    '';
  in {
    checks.upgradeGuard = pkgs.runCommand "upgrade-guard-check" {} ''
      set -eu
      export DATA="$TMPDIR/data"
      state="$TMPDIR/state/app"
      snapshots="$TMPDIR/snapshots"
      backup="$TMPDIR/backup"
      restore="$TMPDIR/restore"
      printf '#!/bin/sh\nexec ${fakeData} backup "$@"\n' > "$backup"
      printf '#!/bin/sh\nexec ${fakeData} restore "$@"\n' > "$restore"
      chmod +x "$backup" "$restore"
      run() {
        ${guard} app "$1" "$state" "$snapshots" 3600 2 "$backup" "$restore"
      }
      count() {
        find "$snapshots" -mindepth 1 -maxdepth 1 -type d | wc -l
      }

      # First run records the version and takes no snapshot.
      echo 1.9 > "$DATA"
      run 1.9
      test "$(cat "$state")" = 1.9
      test ! -e "$snapshots"

      # Same version: nothing happens.
      run 1.9
      test ! -e "$snapshots"

      # Upgrade (version order, not string order): snapshot of the old data.
      run 1.10
      test "$(cat "$state")" = 1.10
      test "$(count)" = 1
      test "$(cat "$snapshots"/*-1.9/data)" = 1.9
      echo 1.10 > "$DATA"

      # Rollback within the window: the snapshot comes back.
      run 1.9
      test "$(cat "$state")" = 1.9
      test "$(cat "$DATA")" = 1.9

      # Two more upgrades: only the newest two snapshots stay.
      sleep 1
      run 1.10
      sleep 1
      echo 1.10 > "$DATA"
      run 1.11
      test "$(count)" = 2
      echo 1.11 > "$DATA"

      # A rollback to a version the newest snapshot isn't from is refused.
      if run 1.9; then exit 1; fi
      test "$(cat "$state")" = 1.11
      test "$(cat "$DATA")" = 1.11

      # So is one whose snapshot is too old.
      touch -d '2 hours ago' "$snapshots"/*-1.10/version
      if run 1.10; then exit 1; fi
      test "$(cat "$DATA")" = 1.11

      # A failed backup leaves the recorded version alone.
      rm "$DATA"
      if run 1.12; then exit 1; fi
      test "$(cat "$state")" = 1.11
      test -z "$(find "$snapshots" -maxdepth 1 -name '*-1.11' ! -name '*.partial')"

      touch "$out"
    '';
  };
}
