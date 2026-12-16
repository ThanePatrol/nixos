{ pkgs }:

let
  plugin = pkgs.tmuxPlugins.mkTmuxPlugin {
    pluginName = "agy-sidebar";
    version = "0.1.0";
    rtpFilePath = "agy-sidebar.tmux";
    src = ./.;

    postInstall = ''
      for f in "$target/agy-sidebar.tmux" "$target"/scripts/*.sh; do
        chmod +x "$f"
        substituteInPlace "$f" \
          --replace-fail '#!/usr/bin/env bash' '#!${pkgs.bash}/bin/bash'
      done

      substituteInPlace "$target/scripts/common.sh" \
        --replace-fail 'TMUX_BIN="''${AGY_SIDEBAR_TMUX:-tmux}"' 'TMUX_BIN="''${AGY_SIDEBAR_TMUX:-${pkgs.tmux}/bin/tmux}"' \
        --replace-fail 'JAQ_BIN="''${AGY_SIDEBAR_JAQ:-jaq}"' 'JAQ_BIN="''${AGY_SIDEBAR_JAQ:-${pkgs.jaq}/bin/jaq}"' \
        --replace-fail 'FZF_BIN="''${AGY_SIDEBAR_FZF:-fzf}"' 'FZF_BIN="''${AGY_SIDEBAR_FZF:-${pkgs.fzf}/bin/fzf}"'

      substituteInPlace "$target/agy-sidebar.tmux" \
        --replace-fail 'TMUX_BIN="''${AGY_SIDEBAR_TMUX:-tmux}"' 'TMUX_BIN="''${AGY_SIDEBAR_TMUX:-${pkgs.tmux}/bin/tmux}"'
    '';
  };

  hook = pkgs.writeShellScriptBin "agy-sidebar-hook" ''
    exec "${plugin}/share/tmux-plugins/agy-sidebar/scripts/hook.sh" "$@"
  '';
in
{
  inherit plugin hook;
}
