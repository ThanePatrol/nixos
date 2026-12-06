{
  pkgs,
  config,
  lib,
  ...
}:

let
  gatherScript = pkgs.writers.writePython3Bin "gather-dates" {
    libraries = with pkgs.python3Packages; [
      requests
      beautifulsoup4
    ];
    flakeIgnore = [
      "E501"
      "W503"
      "F841"
    ];
  } (builtins.readFile ./events.py);
in
{
  users.groups.daters = { };

  sops.templates."collect-dates-env" = {
    content = ''
      JMAP_HOSTNAME="${config.sops.placeholder.jmap_hostname}"
      JMAP_USERNAME="${config.sops.placeholder.jmap_username}"
      JMAP_TOKEN="${config.sops.placeholder.jmap_token}"
      JMAP_RECIPIENTS="${config.sops.placeholder.jmap_recipients}"
      DB_PATH="./events.db"
    '';
    mode = "0400";
  };

  systemd.services.collect-dates = {
    description = "Collect information about potential upcoming dates.";
    after = [ "network.target" ];
    serviceConfig = {
      DynamicUser = true;
      EnvironmentFile = config.sops.templates."collect-dates-env".path;
      SupplementaryGroups = [ "daters" ];
      StateDirectory = "collect-dates";
      ExecStart = "${gatherScript}/bin/gather-dates";
      Restart = "no";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
    };
  };

  systemd.timers.collect-dates = {
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    timerConfig = {
      OnCalendar = "weekly"; # Defaults to Monday at 00:00 AEDT.
      Unit = "collect-dates.service";
      Persistent = true; # Don't run again until it's definitely been a week.
    };
  };
}
