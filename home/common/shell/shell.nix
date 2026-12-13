{
  isWork,
  isDarwin,
  pkgs,
  ...
}:

let
  macExports = ''
    export NIX_PATH=darwin-config=$HOME/.nixpkgs/darwin-configuration.nix:$NIX_PATH
  '';

  macInit = ''
    export LIBRARY_PATH=$HOME/.nix-profile/lib:$LIBRARY_PATH
    export PATH=${pkgs.gnused}/bin:$PATH
    export PATH=${pkgs.coreutils}/bin:$PATH
    export PATH=$PATH:/opt/homebrew/bin
  '';

  workLinuxExports = ''
    export PATH="$PATH:$HOME/.nix-profile/bin"
    export PATH="$PATH:/usr/local/google/home/hmandalidis/go/bin"
    source /etc/bash_completion.d/jjd
    export REPLACE_BLAZE_WITH_DBIP=""
    export CORP_WORK_ENV=true
    export BUGGED_COMMENT_FORMAT=markdown

    # Reads the current baseline CL and exports environment var.
    update_my_baseline_cl() {
      if [[ "$(pwd)" == /google/src/cloud/* ]]; then
        local baseline_cl
        if baseline_cl="$(srcfs get_readonly 2>/dev/null)"; then
          export CORP_BASELINE_CL="$baseline_cl"
          return 0
        fi
      fi
      unset CORP_BASELINE_CL
    }
    autoload -Uz add-zsh-hook
    add-zsh-hook chpwd update_my_baseline_cl
  '';
  # Need the google git first in path instead of oss git
  workExports = ''
    export PATH="/usr/local/git/git-google/bin:$PATH"
  '';

in
{

  programs.zsh = {
    enable = true;
    enableCompletion = true;
    autosuggestion.enable = true;
    defaultKeymap = "emacs";
    envExtra = ''
      export EDITOR="nvim"
      export MANPAGER='nvim +Man!'
    ''
    + (if isDarwin then macExports else "");

    shellAliases = {
      ".." = "cd ..";
      "..." = "cd ../..";
      "...." = "cd ../../..";
      ll = "ls -l";
      ls = "ls --color=auto";
      open = (if isDarwin then "open" else "xdg-open");
      cat = "bat";
      gsed = (if isDarwin then "${pkgs.gnused}/bin/sed" else "");
      nv = "nvim";
      jq = "jaq";
      gbn = "git branch --show-current";
      gc = "git commit -m";
      gp = "git push";
      ga = "git add .";
      gs = "git status -s";
      # hack for resetting clipboard when it starts playing up on macos
      rclip = "sudo launchctl stop com.apple.pboard && sudo launchctl start com.apple.pboard && pbcopy < /dev/null";
      tmux = (if isWork then "tmx2" else "tmux");
    };
    plugins = [
      {
        name = "zsh-autosuggestions";
        src = pkgs.zsh-autosuggestions;
      }
      {
        name = "zsh-syntax-highlighting";
        src = pkgs.zsh-syntax-highlighting;
      }
      {
        name = "powerlevel10k";
        src = pkgs.zsh-powerlevel10k;
        file = "share/zsh-powerlevel10k/powerlevel10k.zsh-theme";
      }
      {
        name = "powerlevel10k-config";
        src = ./p10k-config;
        file = "p10k.zsh";
      }
    ];

    initContent = ''
      # Remove logging of direnv. Revisit when https://github.com/direnv/direnv/pull/1231 is approved
      export DIRENV_LOG_FORMAT=
      eval "$(direnv hook zsh)"

      source "${pkgs.zsh-syntax-highlighting}/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh"

      eval "$(${pkgs.fzf}/bin/fzf --zsh)"

      export PATH=$PATH:$HOME/.local/bin

      bindkey "^[f" forward-word
      bindkey "^[b" backward-word
      bindkey "^[\b" backward-kill-word

      # Edit command in editor
      autoload -z edit-command-line
      zle -N edit-command-line
      bindkey "^X^E" edit-command-line

      # Use # for comments on shell.
      setopt interactivecomments

    ''
    + (if isDarwin then macInit else "")
    + (if isWork then workExports else "")
    + (if isWork && !isDarwin then workLinuxExports else "");
  };
}
