# services.rustic.backups.<name>: periodic rustic backups, shaped after
# nixpkgs' services.restic.backups. rustic reads and writes restic's repository
# format, but its repository string differs (opendal:s3 plus options, not
# s3:https://…) and it neither takes nor honours restic's locks.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  inherit (utils.systemdUtils.unitOptions) unitOption;
  toml = pkgs.formats.toml { };
  cfg = config.services.rustic.backups;

  profileOf = name: backup: toml.generate "rustic-${name}.toml" backup.settings;
  # an absolute -P path replaces rustic's profile search (~/.config/rustic,
  # /etc/rustic, .), and naming any profile skips the implicit rustic.toml
  rusticCmd = name: backup: "${lib.getExe backup.package} -P ${profileOf name backup}";
  doBackup = backup: (backup.settings.backup.snapshots or [ ]) != [ ];
  # rustic 0.12 merges these into [forget] but selects snapshots by
  # [snapshot-filter] alone, so a filter here is silently ignored
  forgetFilters =
    backup: lib.filter (lib.hasPrefix "filter-") (lib.attrNames (backup.settings.forget or { }));
in
{
  options.services.rustic.backups = lib.mkOption {
    description = "Periodic backups to create with rustic.";
    default = { };
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        {
          options = {
            package = lib.mkPackageOption pkgs "rustic" { };

            settings = lib.mkOption {
              type = lib.types.submodule { freeformType = toml.type; };
              default = { };
              description = ''
                The rustic config profile, passed with `-P`. See
                <https://github.com/rustic-rs/rustic/blob/main/config/full.toml>
                for every key. The options below fill parts of it.

                Backend options such as the S3 endpoint, bucket and region can
                only be given here (`repository.options`) or as environment
                variables (`OPENDAL_BUCKET` for opendal's `bucket`), not as
                command-line flags.

                The backup runs when `backup.snapshots` is non-empty. When
                `forget` is set, `rustic forget` runs after it; set
                `forget.prune = true` to prune in the same run. `forget`
                applies to every snapshot group in the repository, including
                other hosts', unless `snapshot-filter` narrows it.

                The profile is in the world-readable Nix store: give secrets
                with `passwordFile` or `environmentFile`, never here.
              '';
              example = lib.literalExpression ''
                {
                  repository.options = {
                    endpoint = "https://s3.us-west-004.backblazeb2.com";
                    bucket = "my-bucket";
                    root = "/restic";
                    region = "us-west-004";
                  };
                  backup.exclude-if-present = [ "CACHEDIR.TAG" ];
                  forget = {
                    prune = true;
                    keep-daily = 7;
                    keep-weekly = 5;
                  };
                }
              '';
            };

            repository = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              description = "Repository to back up to; sets `settings.repository.repository`.";
              example = "opendal:s3";
            };

            passwordFile = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              description = ''
                File holding the repository password, readable by `user`; sets
                `settings.repository.password-file`.
              '';
            };

            environmentFile = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              description = ''
                An EnvironmentFile as described by {manpage}`systemd.exec(5)`,
                e.g. `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` for the S3
                backend, or `RUSTIC_PASSWORD`. The `rustic-<name>` wrapper
                sources it as a shell script, so it must parse the same way in
                both.
              '';
            };

            paths = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = ''
                Paths to back up as one snapshot; sets
                `settings.backup.snapshots`. Empty with no snapshots in
                `settings` makes a forget-only job.
              '';
            };

            exclude = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = ''
                Gitignore-style patterns to exclude, added to
                `settings.backup.globs` with a leading `!`. A pattern without a
                `/` matches at any depth; `*` does not cross `/`.
              '';
              example = [
                ".cache"
                "/home/*/.local/share/Trash"
              ];
            };

            initialize = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Create the repository if it does not exist; sets `settings.backup.init`.";
            };

            extraBackupArgs = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Extra arguments for `rustic backup`.";
            };

            backupPrepareCommand = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              description = "Script run before the backup; a failure skips the backup.";
            };

            backupCleanupCommand = lib.mkOption {
              type = with lib.types; nullOr str;
              default = null;
              description = "Script run after the backup unit stops, whether it succeeded or not.";
            };

            timerConfig = lib.mkOption {
              type = lib.types.nullOr (lib.types.attrsOf unitOption);
              default = {
                OnCalendar = "daily";
                Persistent = true;
              };
              description = ''
                When to run the backup, see {manpage}`systemd.timer(5)`. If
                null, no timer is created.
              '';
            };

            checkTimerConfig = lib.mkOption {
              type = lib.types.nullOr (lib.types.attrsOf unitOption);
              default = null;
              description = ''
                When to run `rustic check` in its own unit,
                `rustic-check-<name>.service`. If null, no check unit is
                created.
              '';
              example = {
                OnCalendar = "monthly";
                Persistent = true;
              };
            };

            checkOpts = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Arguments for `rustic check`.";
              example = [
                "--read-data"
                "--read-data-subset=2%"
              ];
            };

            user = lib.mkOption {
              type = lib.types.str;
              default = "root";
              description = "User the backup and check run as.";
            };

            inhibitsSleep = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Prevent the system from sleeping while backing up.";
            };

            createWrapper = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = ''
                Add a `rustic-<name>` command to the system path that runs
                rustic with this backup's profile and environment file.
              '';
            };
          };

          config.settings = {
            repository = {
              repository = lib.mkIf (config.repository != null) config.repository;
              password-file = lib.mkIf (config.passwordFile != null) config.passwordFile;
              cache-dir = lib.mkDefault "/var/cache/rustic-backups-${name}";
            };
            backup = {
              snapshots = lib.mkIf (config.paths != [ ]) [ { sources = config.paths; } ];
              globs = lib.mkIf (config.exclude != [ ]) (map (p: "!" + p) config.exclude);
              init = lib.mkIf config.initialize true;
            };
          };
        }
      )
    );
  };

  config = lib.mkIf (cfg != { }) {
    assertions = lib.flatten (
      lib.mapAttrsToList (name: backup: [
        {
          assertion = doBackup backup || backup.settings ? forget;
          message = "services.rustic.backups.${name}: nothing to run; set paths, settings.backup.snapshots or settings.forget";
        }
        {
          assertion = forgetFilters backup == [ ];
          message = "services.rustic.backups.${name}: rustic ignores ${lib.concatStringsSep ", " (forgetFilters backup)} under settings.forget, so forget would act on every snapshot; move them to settings.snapshot-filter";
        }
      ]) cfg
    );

    systemd.services =
      lib.mapAttrs' (
        name: backup:
        let
          rustic = rusticCmd name backup;
          inhibit = utils.escapeSystemdExecArgs [
            "${config.systemd.package}/bin/systemd-inhibit"
            "--mode=block"
            "--who=rustic"
            "--what=sleep"
            "--why=Scheduled backup ${name}"
          ];
        in
        lib.nameValuePair "rustic-backups-${name}" {
          description = "rustic backup ${name}";
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          restartIfChanged = false;
          unitConfig.RequiresMountsFor = lib.mkIf (lib.hasPrefix "/" (
            backup.settings.repository.repository or ""
          )) [ backup.settings.repository.repository ];
          # unit scripts run under `sh -e`, so any failing line stops the backup
          preStart = lib.mkIf (backup.backupPrepareCommand != null) backup.backupPrepareCommand;
          postStop = lib.mkIf (backup.backupCleanupCommand != null) backup.backupCleanupCommand;
          serviceConfig = {
            Type = "oneshot";
            User = backup.user;
            ExecStart =
              lib.optional (doBackup backup) (
                lib.optionalString backup.inhibitsSleep "${inhibit} "
                + "${rustic} backup ${utils.escapeSystemdExecArgs backup.extraBackupArgs}"
              )
              ++ lib.optional (backup.settings ? forget) "${rustic} forget";
            CacheDirectory = "rustic-backups-${name}";
            CacheDirectoryMode = "0700";
          }
          // lib.optionalAttrs (backup.environmentFile != null) {
            EnvironmentFile = backup.environmentFile;
          };
        }
      ) cfg
      // lib.mapAttrs' (
        name: backup:
        lib.nameValuePair "rustic-check-${name}" {
          description = "rustic check ${name}";
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          restartIfChanged = false;
          serviceConfig = {
            Type = "oneshot";
            User = backup.user;
            ExecStart = "${rusticCmd name backup} check ${utils.escapeSystemdExecArgs backup.checkOpts}";
            CacheDirectory = "rustic-backups-${name}";
            CacheDirectoryMode = "0700";
          }
          // lib.optionalAttrs (backup.environmentFile != null) {
            EnvironmentFile = backup.environmentFile;
          };
        }
      ) (lib.filterAttrs (_: b: b.checkTimerConfig != null) cfg);

    systemd.timers =
      lib.mapAttrs' (
        name: backup:
        lib.nameValuePair "rustic-backups-${name}" {
          wantedBy = [ "timers.target" ];
          inherit (backup) timerConfig;
          unitConfig.X-OnlyManualStart = true;
        }
      ) (lib.filterAttrs (_: b: b.timerConfig != null) cfg)
      // lib.mapAttrs' (
        name: backup:
        lib.nameValuePair "rustic-check-${name}" {
          wantedBy = [ "timers.target" ];
          timerConfig = backup.checkTimerConfig;
          unitConfig.X-OnlyManualStart = true;
        }
      ) (lib.filterAttrs (_: b: b.checkTimerConfig != null) cfg);

    environment.systemPackages = lib.mapAttrsToList (
      name: backup:
      pkgs.writeShellScriptBin "rustic-${name}" ''
        set -e
        ${lib.optionalString (backup.environmentFile != null) ''
          set -a
          source ${lib.escapeShellArg backup.environmentFile}
          set +a
        ''}
        exec ${rusticCmd name backup} "$@"
      ''
    ) (lib.filterAttrs (_: b: b.createWrapper) cfg);
  };
}
