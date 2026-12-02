{ osConfig, ... }:

{
  programs.rclone = {
    enable = true;
    remotes = {
      b2backup = {
        config = {
          type = "b2";
          hard_delete = true;
        };
        secrets = {
          account = osConfig.sops.secrets.backblaze_key_id.path;
          key = osConfig.sops.secrets.backblaze_application_key.path;
        };
      };
      b2crypt = {
        config = {
          type = "crypt";
          remote = "b2backup:thane-patrol-ironwolfs";
          filename_encryption = "standard";
          directory_name_encryption = true;
        };
        secrets = {
          password = osConfig.sops.secrets.rclone_crypt_password.path;
          password2 = osConfig.sops.secrets.rclone_crypt_salt.path;
        };
      };
    };

  };
}
