{...}: {
  den.aspects.wireless.nixos = {config, ...}: {
    # wpa-supplicant and systemd networking
    # Hardened wpa_supplicant runs unprivileged in NixOS 26.05.
    sops.secrets.wirelessEnv = {
      group = "wpa_supplicant";
      mode = "0440";
      restartUnits = ["wpa_supplicant.service"];
    };
    networking.useNetworkd = true;
    systemd.network.enable = true;
    networking.wireless = {
      enable = true;
      secretsFile = config.sops.secrets.wirelessEnv.path;
      networks.NPSCOMMERCIAL.pskRaw = "ext:PSK_NPSCOMMERCIAL";
      networks.WiFi-3040.pskRaw = "ext:PSK_WIFI3040";
    };

    # wpa_supplicant can stop scanning after a failed connection attempt and
    # stay disconnected indefinitely, even once its networks are back in range.
    # These hosts are left running unattended, so restart it once the Wi-Fi has
    # been down for five minutes, and at most every five minutes after that.
    systemd.services.wifi-watchdog = {
      description = "Restart wpa_supplicant when the Wi-Fi stays disconnected";
      serviceConfig = {
        Type = "oneshot";
        RuntimeDirectory = "wifi-watchdog";
        RuntimeDirectoryPreserve = true;
        # Only the restarts are worth keeping, not a start and finish a minute.
        SyslogLevel = "notice";
        LogLevelMax = "notice";
      };
      script = ''
        since=/run/wifi-watchdog/down-since
        found=false
        for wireless in /sys/class/net/*/wireless; do
          [ -e "$wireless" ] || continue
          found=true
          if [ "$(cat "''${wireless%/wireless}/operstate")" = up ]; then
            rm -f "$since"
            exit 0
          fi
        done
        $found || exit 0

        now=$(date +%s)
        if [ ! -s "$since" ]; then
          echo "$now" > "$since"
          exit 0
        fi
        down=$(( now - $(cat "$since") ))
        if [ "$down" -ge 300 ]; then
          echo "Wi-Fi disconnected for $(( down / 60 )) minutes; restarting wpa_supplicant"
          systemctl restart wpa_supplicant.service
          echo "$now" > "$since"
        fi
      '';
    };
    systemd.timers.wifi-watchdog = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
      };
    };
  };
}
