{den, ...}: let
  hostName = "nextcloud.npscommercial.com.au";
  # config/, data/ and home/ (store apps). The database is on the main disk.
  disk = "/mnt/nextcloud";
  # Nightly copies of what a restore needs besides the user files, kept on the
  # main disk with the live database.
  backup = "/var/backup";
  # nginx serves Nextcloud here; Caddy terminates TLS in front of it.
  port = 8080;
in {
  den.aspects.nextcloud = {
    includes = [den.aspects.caddy];
    nixos = {
      config,
      lib,
      pkgs,
      ...
    }: let
      ffmpeg = pkgs.ffmpeg-headless;
      # Stops push notifications looping forever on long file paths, which hangs
      # uploads: https://github.com/nextcloud/notifications/issues/3598
      # Remove once nixpkgs has 35.0.4; newer versions already skip it.
      nextcloud = pkgs.nextcloud35.overrideAttrs (old: {
        patches =
          (old.patches or [])
          ++ lib.optional (lib.versionOlder old.version "35.0.4") (pkgs.fetchpatch2 {
            name = "nextcloud-shorten-multibyte-string.patch";
            url = "https://github.com/nextcloud/server/commit/d93a1122a20567121a819c13d383ca61449d29fa.patch?full_index=1";
            hash = "sha256-vyre8SZ/dl7CAvN6AP1w9gDQ9PDEh8l35KKEvFhKyKU=";
          });
      });
    in {
      # The disk's top level stays root's, so each directory under it can have
      # its own owner: systemd-tmpfiles refuses to cross from one non-root owner
      # to another.
      systemd.tmpfiles.rules = [
        "d ${disk} 0755 root root -"
        "d ${backup}/nextcloud 0700 root root -"
      ];

      services.nextcloud = {
        enable = true;
        package = nextcloud;
        inherit hostName;
        home = "${disk}/home";
        datadir = disk;
        https = true;
        maxUploadSize = "16G";
        configureRedis = true;
        database.createLocally = true;
        config.dbtype = "pgsql";
        # Apps stay with the app store, as they were under Docker.
        appstoreEnable = true;
        # External storage on the office's SMB shares.
        phpExtraExtensions = all: [all.smbclient];
        settings = {
          # Caddy terminates TLS, so nginx sees plain HTTP from 127.0.0.1.
          trusted_proxies = ["127.0.0.1" "::1"];
          overwriteprotocol = "https";
          # The module leaves this unset; Circles needs it to know its own instance.
          "overwrite.cli.url" = "https://${hostName}";
          default_phone_region = "AU";
          maintenance_window_start = 1;
          skeletondirectory = "";
          log_type = "syslog";
          loglevel = 2;
          activity_use_cached_mountpoints = true;
          enabledPreviewProviders = [
            "OC\\Preview\\Image"
            "OC\\Preview\\HEIC"
            "OC\\Preview\\TIFF"
            "OC\\Preview\\Movie"
          ];
          preview_max_x = 1024;
          preview_max_y = 1024;
          preview_ffmpeg_path = lib.getExe ffmpeg;
          # Memories' bundled helpers are built for other distributions. With
          # exiftool_no_local it runs its bundled exiftool script through the
          # perl on PATH; memories.exiftool only satisfies its detection check.
          "memories.exiftool" = lib.getExe pkgs.exiftool;
          "memories.exiftool_no_local" = true;
          "memories.vod.ffmpeg" = lib.getExe ffmpeg;
          "memories.vod.ffprobe" = lib.getExe' ffmpeg "ffprobe";
        };
      };

      # Nextcloud lifts PHP's own time limit for WebDAV, so a stuck request would
      # otherwise run forever. This also ends any single transfer over an hour.
      services.phpfpm.pools.nextcloud.settings = {
        request_terminate_timeout = "3600s";
        request_slowlog_timeout = "60s";
        slowlog = "/var/log/phpfpm-nextcloud-slow.log";
      };

      # Memories needs perl wherever Nextcloud code runs. PHP-FPM finds it
      # through the system profile; the units that run occ need it on their own
      # PATH. A first indexing run can last hours, so a changed cron unit waits
      # for the next timer run instead of restarting (and blocking) activation.
      environment.systemPackages = [pkgs.perl];
      systemd.services.nextcloud-setup.path = [pkgs.perl];
      systemd.services.nextcloud-update-db.path = [pkgs.perl];
      systemd.services.nextcloud-cron = {
        path = [pkgs.perl];
        restartIfChanged = false;
      };

      # Keep the UID the data was written with under Docker.
      users.users.nextcloud.uid = 33;
      users.groups.nextcloud.gid = 33;

      services.nginx.virtualHosts.${hostName}.listen = [
        {
          addr = "127.0.0.1";
          inherit port;
        }
      ];

      services.caddy.virtualHosts.${hostName}.extraConfig = ''
        header Strict-Transport-Security "max-age=15552000; includeSubDomains"
        reverse_proxy 127.0.0.1:${toString port}
      '';

      # The host's single PostgreSQL instance. Each native service gets its own
      # database and role, reached over the local socket with peer authentication.
      services.postgresql.package = pkgs.postgresql_17;

      # zstd's --rsyncable output keeps successive dumps deduplicable.
      services.postgresqlBackup = {
        enable = true;
        databases = ["nextcloud"];
        location = "${backup}/postgresql";
        compression = "zstd";
      };

      # config.php holds the instance's secret and password salt. A restored
      # database cannot read its stored credentials without them. An empty file,
      # as a full disk can leave, fails instead of replacing the last good copy.
      systemd.services.nextcloud-config-backup = {
        description = "Back up Nextcloud's config.php";
        startAt = config.services.postgresqlBackup.startAt;
        unitConfig.RequiresMountsFor = [disk];
        serviceConfig.Type = "oneshot";
        script = ''
          test -s ${disk}/config/config.php
          install -m 0600 ${disk}/config/config.php ${backup}/nextcloud/config.php.new
          mv ${backup}/nextcloud/config.php.new ${backup}/nextcloud/config.php
        '';
      };

      # A rollback after an upgrade puts back the database and config.php (which
      # records the version) saved just before it, and the store apps the upgrade
      # may have updated. Nextcloud refuses to run on newer data otherwise.
      nps.upgradeGuard.nextcloud = let
        runuser = "${pkgs.util-linux}/bin/runuser";
        pg = "${config.services.postgresql.package}/bin";
      in {
        inherit (nextcloud) version;
        services = ["nextcloud-setup.service" "phpfpm-nextcloud.service"];
        needs = ["postgresql.target" "redis-nextcloud.service"];
        path = [pkgs.gnutar];
        backup = ''
          ${runuser} -u postgres -- ${pg}/pg_dump -Fc nextcloud > "$1/nextcloud.dump"
          cp -p ${disk}/config/config.php "$1/config.php"
          tar -C ${disk}/home -cpf "$1/store-apps.tar" store-apps
        '';
        restore = ''
          ${runuser} -u postgres -- ${pg}/dropdb --force nextcloud
          ${runuser} -u postgres -- ${pg}/createdb -O nextcloud nextcloud
          ${runuser} -u postgres -- ${pg}/pg_restore --exit-on-error --single-transaction -d nextcloud < "$1/nextcloud.dump"
          cp -p "$1/config.php" ${disk}/config/config.php
          rm -rf ${disk}/home/store-apps
          tar -C ${disk}/home -xpf "$1/store-apps.tar"
          # Cached app versions and settings belong to the newer release.
          ${lib.getExe' pkgs.redis "redis-cli"} -s ${config.services.redis.servers.nextcloud.unixSocket} FLUSHALL
        '';
      };

      nps.deployment.health = {
        requiredSystemdUnits = [
          "postgresql.service"
          "redis-nextcloud.service"
          "phpfpm-nextcloud.service"
          "nginx.service"
        ];
        requiredCommands = [
          {
            name = "Nextcloud answering through Caddy";
            command = "${lib.getExe pkgs.curl} --fail --silent --show-error --max-time 10 --resolve ${hostName}:443:127.0.0.1 https://${hostName}/status.php | ${lib.getExe pkgs.jq} --exit-status '.installed and (.maintenance | not) and (.needsDbUpgrade | not)' >/dev/null";
          }
        ];
      };
    };
  };
}
