{ pkgs, lib, ... }:

{
  users.groups.daters = { };

  systemd.services.collect-dates = {
    description = "Collect information about potential upcoming dates.";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    serviceConfig = {
      DynamicUser = true;
      Environment = "DB_PATH=./events.db";
      SupplementaryGroups = [ "daters" ];
      StateDirectory = "collect-dates";
      ExecStart = ''${pkgs.python3}/bin/python3 "${builtins.readFile ./events.py}"'';
      Restart = "always";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
    };
  };
}
