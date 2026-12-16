{
  isDarwin,
  theme,
  pkgs,
  ...
}:

let
  themeString = builtins.replaceStrings [ "Catppuccin-" ] [ "" ] theme;

  getLastTwoDirs = pkgs.writeShellScriptBin "get-last-two-dirs" ''
    last_three="$(awk '{split($0,arr,"/"); print arr[length(arr)-1],arr[length(arr)]}' | tr ' ' '/')"
    echo $last_three
  '';

  # We could add this to a agy.nix or similar but it would be messy with work vs home differences.
  # Manually manage the config file that actually calls this for now.
  agyStatusLine = pkgs.writeShellScriptBin "get-agent-status" ''
    input=$(</dev/stdin)

    IFS='|' read -r state confirm <<< "$(printf '%s' "$input" | ${pkgs.jaq}/bin/jaq -r '"\(.agent_state // "")|\(.tool_confirmation_pending // false)"')"
    if [ -n "$TMUX" ]; then
    	if [ "$confirm" == 'true' ] || [ "$state" == 'reviewing' ] || [ "$state" == 'tool_use' ]; then
    		tmux set-option -w -t "$TMUX_PANE" @llm_status " "
    	elif [ "$state" == 'idle' ]; then
    		tmux set-option -w -t "$TMUX_PANE" @llm_status "✅ "
    	elif [ "$state" == 'working' ]; then
    		tmux set-option -w -t "$TMUX_PANE" @llm_status " "
    	fi
      # The only status we miss here is authenticating, which I don't care about.
    fi
  '';

  agySidebar = import ./tmux-agy-sidebar { inherit pkgs; };

in
{
  home.packages = [
    pkgs.tmux
    agyStatusLine
    agySidebar.hook
  ];

  programs.tmux = {
    terminal = "tmux-256color";
    enable = true;
    mouse = true;
    shortcut = "a";
    baseIndex = 1;
    historyLimit = 20000;
    keyMode = "vi";

    plugins = [
      pkgs.tmuxPlugins.catppuccin
      pkgs.tmuxPlugins.vim-tmux-navigator
      agySidebar.plugin
    ];

    extraConfig = ''
      bind-key & kill-window
      bind-key x kill-pane

      set-option -g renumber-windows on
      # CRL + Shift + key to left/right a window
      bind-key -n C-S-h previous-window
      bind-key -n C-S-l next-window

      # allow apps inside tmux to set clipboard
      set -gs set-clipboard on
      set -as terminal-features ',xterm-256color:clipboard'

      # To improve `<cmd> | osc copy` experience
      set -g input-buffer-size 104857600 # 10MiB, default is 1MiB

      # fixes colors inside neovim
      set -ga terminal-overrides ",*256col*:Tc"

      # Enter search mode immediately
      bind-key / copy-mode \; send-key ?

      # copy highlighted content when drag finished
      bind-key -T copy-mode-vi MouseDragEnd1Pane send-keys -X copy-pipe-and-cancel

      # Images
      set -gwsq allow-passthrough on

      # set theme
      set-option -g @catppuccin_flavor '${themeString}'
      # theming and font fixing
      set -g @catppuccin_no_patched_fonts_theme_enabled on
      set -g @catppuccin_date_time "%Y-%m-%d %H:%M"

      # Set right status bar
      set -g status-right ""
      set -ag status-right "#{E:@catppuccin_status_application}"
      set -ag status-right "#{E:@catppuccin_status_session}"
      set -ag status-right "#{E:@catppuccin_status_date_time}"
      set -g status-right-length 100

      # Set window names
      set -g status-left ""
      set -g window-status-current-format "#[fg=#11111b,bg=#{@thm_mauve}] #I #[fg=#cdd6f4,bg=#{@thm_surface_1}] #(echo #{pane_current_path} | ${getLastTwoDirs}/bin/get-last-two-dirs) #{@llm_status}"
      set -g window-status-format "#[fg=#11111b,bg=#{@thm_overlay_2}] #I #[fg=#cdd6f4,bg=#{@thm_surface_0}] #(echo #{pane_current_path} | ${getLastTwoDirs}/bin/get-last-two-dirs) #{@llm_status}"

      # launch new pane in current dir
      bind '"' split-window -v -c "#{pane_current_path}"
      bind % split-window -h -c "#{pane_current_path}"
      bind c new-window -c "#{pane_current_path}"

      # set default shell to zsh instead of sh https://github.com/tmux/tmux/issues/4166
      set -g default-command '$SHELL'
    '';
  };

}
