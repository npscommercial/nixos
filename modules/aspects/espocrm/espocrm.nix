{
  den,
  lib,
  ...
}: let
  hostName = "espocrm.npscommercial.net.au";
  images = import ../_dockerfile.nix lib ./Dockerfile;
  dataDir = "/var/lib/espocrm";
  network = "espocrm";
  port = 8083;
  containers = ["espocrm" "espocrm-daemon" "espocrm-db"];
  # Upgrades replace everything else in the image; only these hold state.
  appVolumes = map (dir: "${dataDir}/${dir}:/var/www/html/${dir}") ["data" "custom" "client/custom"];
in {
  den.aspects.espocrm = {
    includes = [den.aspects.caddy];
    nixos = {
      config,
      lib,
      pkgs,
      ...
    }: {
      # ESPOCRM_DATABASE_PASSWORD, MARIADB_PASSWORD (the same value) and
      # ESPOCRM_ADMIN_PASSWORD, as environment lines. Kept in its own file so
      # only LS1 and Matt can read it.
      sops.secrets.espocrmEnv.sopsFile = ../../secrets/espocrm.yaml;

      virtualisation.oci-containers.containers = {
        # Installs on first start and migrates the database after upgrades.
        espocrm = {
          image = images.espocrm;
          networks = [network];
          ports = ["127.0.0.1:${toString port}:80"];
          volumes = appVolumes;
          environmentFiles = [config.sops.secrets.espocrmEnv.path];
          environment = {
            ESPOCRM_DATABASE_PLATFORM = "Mysql";
            ESPOCRM_DATABASE_HOST = "espocrm-db";
            ESPOCRM_SITE_URL = "https://${hostName}";
            ESPOCRM_TIME_ZONE = "Australia/Brisbane";
            ESPOCRM_DATE_FORMAT = "DD/MM/YYYY";
            ESPOCRM_WEEK_START = "1";
          };
          dependsOn = ["espocrm-db"];
        };
        # Scheduled jobs and the job queue. The image's daemon script exits 0
        # if EspoCRM is not installed yet, which systemd takes as a clean stop,
        # so wait here until the main container has finished installing.
        espocrm-daemon = {
          image = images.espocrm;
          networks = [network];
          # The image's stop signal is Apache's SIGWINCH, which bash and PHP
          # ignore, so stops waited for the kill. An init process passes on
          # SIGTERM instead.
          extraOptions = ["--init" "--stop-signal=SIGTERM"];
          entrypoint = "bash";
          cmd = ["-c" "until bin/command app-check >/dev/null 2>&1; do sleep 5; done; exec docker-daemon.sh"];
          volumes = appVolumes;
          dependsOn = ["espocrm"];
        };
        espocrm-db = {
          image = images.db;
          networks = [network];
          volumes = ["${dataDir}/database:/var/lib/mysql"];
          environmentFiles = [config.sops.secrets.espocrmEnv.path];
          environment = {
            MARIADB_DATABASE = "espocrm";
            MARIADB_USER = "espocrm";
            MARIADB_RANDOM_ROOT_PASSWORD = "yes";
            # Upgrade the system tables on start after a new minor version.
            MARIADB_AUTO_UPGRADE = "1";
          };
        };
      };

      # The containers chown their own folders (MariaDB runs as uid 999), and a
      # "d" line with an owner would hand them back to root on every
      # activation. Only the parents get an owner; the rest are created
      # if missing and otherwise left alone.
      systemd.tmpfiles.rules =
        map (dir: "d ${dataDir}/${dir} 0755 root root") ["" "client"]
        ++ map (dir: "d ${dataDir}/${dir} - - -") ["data" "custom" "client/custom" "database"];

      # Podman does not create named networks itself. Containers on this one
      # find each other by name through Podman's DNS server on the bridge.
      systemd.services =
        {
          podman-network-espocrm = {
            description = "Podman network for EspoCRM";
            path = [config.virtualisation.podman.package];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            script = "podman network exists ${network} || podman network create --interface-name=${network}0 ${network}";
          };
        }
        // lib.genAttrs (map (name: "podman-${name}") containers) (name: {
          requires = ["podman-network-espocrm.service"];
          after = ["podman-network-espocrm.service"];
          restartTriggers = lib.optional (lib.elem name ["podman-espocrm" "podman-espocrm-db"]) config.sops.secrets.espocrmEnv.sopsFileHash;
          # The daemon ends on SIGTERM with 143, which is a clean stop here.
          serviceConfig.SuccessExitStatus = lib.mkIf (name == "podman-espocrm-daemon") [143];
        });
      networking.firewall.interfaces."${network}0".allowedUDPPorts = [53];

      services.caddy.virtualHosts.${hostName}.extraConfig = ''
        reverse_proxy 127.0.0.1:${toString port}
      '';

      # A rollback after an upgrade puts back the database and the config files
      # (which record the version) saved just before it. The cache is cleared, as
      # it comes from the newer release.
      nps.upgradeGuard.espocrm = let
        podman = lib.getExe config.virtualisation.podman.package;
        # Runs a client in the database container as the app's own account.
        sql = command: "${podman} exec -i espocrm-db sh -c 'MYSQL_PWD=\"$MARIADB_PASSWORD\" exec ${command} -u\"$MARIADB_USER\" \"$@\"' sh";
        waitForDb = ''
          for _ in $(seq 60); do
            ${sql "mariadb-admin"} ping >/dev/null 2>&1 && break
            sleep 2
          done
        '';
      in {
        version = builtins.head (builtins.match "[^:]+:([^@]+)@.*" images.espocrm);
        services = ["podman-espocrm.service" "podman-espocrm-daemon.service"];
        needs = ["podman-espocrm-db.service"];
        backup = ''
          ${waitForDb}
          ${sql "mariadb-dump"} --single-transaction --no-tablespaces --databases espocrm > "$1/espocrm.sql"
          cp -p ${dataDir}/data/config.php ${dataDir}/data/config-internal.php "$1/"
        '';
        restore = ''
          ${waitForDb}
          ${sql "mariadb"} -e "DROP DATABASE espocrm"
          ${sql "mariadb"} < "$1/espocrm.sql"
          cp -p "$1/config.php" "$1/config-internal.php" ${dataDir}/data/
          if [ -d ${dataDir}/data/cache ]; then find ${dataDir}/data/cache -mindepth 1 -delete; fi
        '';
      };

      nps.deployment.health = {
        requiredSystemdUnits = map (name: "podman-${name}.service") containers;
        requiredCommands = [
          {
            name = "EspoCRM answering through Caddy";
            command = "${lib.getExe pkgs.curl} --fail --silent --show-error --max-time 10 --resolve ${hostName}:443:127.0.0.1 https://${hostName}/ >/dev/null";
          }
        ];
      };
    };
  };
}
