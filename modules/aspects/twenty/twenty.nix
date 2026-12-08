{
  den,
  lib,
  ...
}: let
  hostName = "twenty.npscommercial.net.au";
  images = import ../_dockerfile.nix lib ./Dockerfile;
  # Files and database, kept where the Docker deployment had them.
  dataDir = "/opt/docker/twenty";
  network = "twenty";
  containers = ["twenty" "twenty-worker" "twenty-db" "twenty-redis"];
in {
  den.aspects.twenty = {
    includes = [den.aspects.caddy];
    nixos = {
      config,
      lib,
      pkgs,
      ...
    }: let
      # Settings shared by the server and the worker.
      app = {
        image = images.twenty;
        networks = [network];
        extraOptions = [
          # Node has no SIGTERM handler and ignores the signal as PID 1, so
          # an init process stands in front of it and stops take no time.
          "--init"
          # Twenty hands out its public address for some calls back to itself,
          # such as file upload URLs for logic functions. Resolve that name to
          # Caddy on the host, so those calls don't meet Cloudflare Access.
          "--add-host=${hostName}:host-gateway"
        ];
        volumes = ["${dataDir}/storage:/app/packages/twenty-server/.local-storage"];
        environmentFiles = [config.sops.secrets.twentyEnv.path];
        environment = {
          SERVER_URL = "https://${hostName}";
          # Logic functions call the API here instead of through the public
          # name, which Cloudflare Access now sits in front of. The worker runs
          # functions too, so this is the server's name on the Podman network.
          SERVER_INTERNAL_URL = "http://twenty:3000";
          REDIS_URL = "redis://twenty-redis:6379";
          STORAGE_TYPE = "local";
          # Run the code that installed apps ship (logic functions) as child
          # processes in the container. The production default disables them.
          LOGIC_FUNCTION_TYPE = "LOCAL";
        };
      };
    in {
      # PG_DATABASE_URL, APP_SECRET and POSTGRES_PASSWORD (the password in
      # PG_DATABASE_URL), as environment lines.
      sops.secrets.twentyEnv.sopsFile = ../../secrets/twenty.yaml;

      virtualisation.oci-containers.containers = {
        twenty = lib.recursiveUpdate app {
          ports = ["127.0.0.1:3000:3000"];
          environment.NODE_PORT = "3000";
          dependsOn = ["twenty-db" "twenty-redis"];
        };
        twenty-worker = lib.recursiveUpdate app {
          # The worker:prod script, without yarn, which exits 1 on SIGTERM.
          cmd = ["node" "dist/queue-worker/queue-worker"];
          # The server runs migrations and registers cron jobs.
          environment = {
            DISABLE_DB_MIGRATIONS = "true";
            DISABLE_CRON_JOBS_REGISTRATION = "true";
          };
          dependsOn = ["twenty"];
        };
        twenty-db = {
          image = images.db;
          networks = [network];
          volumes = ["${dataDir}/database:/var/lib/postgresql/data"];
          # Only read when the data directory is empty, so a restore into a
          # fresh directory initialises with the password the server expects.
          environmentFiles = [config.sops.secrets.twentyEnv.path];
          environment.POSTGRES_USER = "postgres";
        };
        twenty-redis = {
          image = images.redis;
          networks = [network];
          # Twenty's job queue must not lose entries to eviction.
          cmd = ["--maxmemory-policy" "noeviction"];
        };
      };

      # Podman does not create named networks itself. Containers on this one
      # find each other by name through Podman's DNS server on the bridge.
      systemd.services =
        {
          podman-network-twenty = {
            description = "Podman network for Twenty";
            path = [config.virtualisation.podman.package];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            script = "podman network exists ${network} || podman network create --interface-name=${network}0 ${network}";
          };
        }
        // lib.genAttrs (map (name: "podman-${name}") containers) (name: {
          requires = ["podman-network-twenty.service"];
          after = ["podman-network-twenty.service"];
          restartTriggers = lib.optional (lib.elem name ["podman-twenty" "podman-twenty-worker"]) config.sops.secrets.twentyEnv.sopsFileHash;
          # Node ends on SIGTERM with 143, which is a clean stop here.
          serviceConfig.SuccessExitStatus = lib.mkIf (lib.elem name ["podman-twenty" "podman-twenty-worker"]) [143];
        });
      networking.firewall.interfaces."${network}0".allowedUDPPorts = [53];

      services.caddy.virtualHosts.${hostName}.extraConfig = ''
        reverse_proxy 127.0.0.1:3000
      '';

      # A rollback after an upgrade puts back the database saved just before it.
      # The queue and cache are emptied, as their entries come from the newer
      # release. Uploaded files stay as they are.
      nps.upgradeGuard.twenty = let
        podman = lib.getExe config.virtualisation.podman.package;
        pg = command: "${podman} exec -i twenty-db ${command} -U postgres";
        waitForDb = ''
          for _ in $(seq 60); do
            ${pg "pg_isready"} -q && break
            sleep 2
          done
        '';
      in {
        version = builtins.head (builtins.match "[^:]+:([^@]+)@.*" images.twenty);
        services = ["podman-twenty.service" "podman-twenty-worker.service"];
        needs = ["podman-twenty-db.service" "podman-twenty-redis.service"];
        backup = ''
          ${waitForDb}
          ${pg "pg_dump"} -Fc default > "$1/twenty.dump"
        '';
        restore = ''
          ${waitForDb}
          ${pg "dropdb"} --force default
          ${pg "createdb"} default
          ${pg "pg_restore"} --exit-on-error --single-transaction -d default < "$1/twenty.dump"
          ${podman} exec twenty-redis redis-cli FLUSHALL
        '';
      };

      nps.deployment.health = {
        requiredSystemdUnits = map (name: "podman-${name}.service") containers;
        requiredCommands = [
          {
            name = "Twenty answering through Caddy";
            command = "${lib.getExe pkgs.curl} --fail --silent --show-error --max-time 10 --resolve ${hostName}:443:127.0.0.1 https://${hostName}/healthz >/dev/null";
          }
          {
            # The entrypoint starts the server even when the upgrade fails, so
            # check Twenty's own record of the instance and every workspace.
            name = "Twenty upgrades complete";
            # A Twenty command takes several seconds just to boot.
            timeout = 60;
            command = "${lib.getExe config.virtualisation.podman.package} exec -e FORCE_COLOR=0 -e NO_COLOR=1 twenty yarn command:prod upgrade:status | ${lib.getExe pkgs.gnused} 's/\\x1b\\[[0-9;]*m//g' | ${lib.getExe pkgs.gnugrep} -qzE 'Instance: Up to date.*Workspaces: [0-9]+ up to date, 0 behind, 0 failed'";
          }
        ];
      };
    };
  };
}
