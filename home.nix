{
  config,
  lib,
  pkgs,
  inputs,
  stateVersion,
  hostname,
  username,
  ...
}: let
  home = "/home/${username}";
  dotfiles =
    config.lib.file.mkOutOfStoreSymlink "${home}/.flake/config";
  hostDotfiles =
    config.lib.file.mkOutOfStoreSymlink "${home}/.flake/hosts/${hostname}/config";

  # Like home.file, but links straight to the repo instead of through
  # /nix/store, for files the app rewrites itself (apps like Claude Code can't
  # write through the store hop). Existing regular files are moved to *.bak.
  mkWritableLinks = links:
    lib.hm.dag.entryAfter ["writeBoundary"] (lib.concatLines (lib.mapAttrsToList (target: source: ''
        if [ -e "${home}/${target}" ] && [ ! -L "${home}/${target}" ]; then
          run mv "${home}/${target}" "${home}/${target}.bak"
        fi
        run mkdir -p "$(dirname "${home}/${target}")"
        run ln -sfn "${home}/.flake/config/${source}" "${home}/${target}"
      '')
      links));

  gsettingsSchemas = pkgs.gsettings-desktop-schemas;
  gsettingsDatadir = "${gsettingsSchemas}/share/gsettings-schemas/${gsettingsSchemas.name}";

  # Unwrapped GTK 3 apps (e.g. gimp) launched via systemd/niri need the gtk3
  # schema (org.gtk.Settings.FileChooser) and a gdk-pixbuf svg loader in the
  # user-manager env, else they abort on startup. Fed in via environment.d below.
  gtk3Datadir = "${pkgs.gtk3}/share/gsettings-schemas/${pkgs.gtk3.name}";

  # gdk-pixbuf loaders (raster) + librsvg's svg loader.
  gdkPixbufLoaders =
    pkgs.runCommand "gdk-pixbuf-loaders.cache" {
      nativeBuildInputs = [pkgs.gdk-pixbuf.dev];
    } ''
      gdk-pixbuf-query-loaders \
        ${pkgs.gdk-pixbuf}/lib/gdk-pixbuf-2.0/2.10.0/loaders/*.so \
        ${pkgs.librsvg}/lib/gdk-pixbuf-2.0/2.10.0/loaders/*.so \
        > $out
    '';
in {
  programs = {
    home-manager.enable = true;

    direnv = {
      enable = true;
      nix-direnv.enable = true;
    };

    zsh = {
      enable = true;
      autosuggestion.enable = true;
      enableCompletion = true;
      enableVteIntegration = true;
      initContent = "source $HOME/.config/zsh/init.zsh";
    };

    ssh = {
      enable = true;
      enableDefaultConfig = false;
      settings = let
        ownHosts = lib.concatMap (h: [h "${h}.local" "${h}.*.ts.net"]) ["mira" "roe2" "hei"];
      in {
        "Match !host ${lib.concatStringsSep "," ownHosts} exec \"/bin/sh -c '[ x$TERM != xxterm-rex ]'\"".SetEnv.TERM = "xterm-256color";
      };
    };

    claude-code = {
      enable = true;
      package = pkgs.llm-agents.claude-code;
      # The nixpkgs build sets PLAYWRIGHT_BROWSERS_PATH to the matching Nix browsers.
      mcpServers.playwright = {
        command = "${pkgs.playwright-mcp}/bin/playwright-mcp";
        args = ["--headless"];
      };
      context = ''
        ## Playwright (NixOS)
        - Browsers come from Nix (`$PLAYWRIGHT_BROWSERS_PATH`). Never run `playwright install` and don't install `playwright` from npm.
        - For interactive browsing, use the `playwright` MCP server.
        - For scripts (repeatable e2e runs, video recording), link the Nix library next to the script with `ln -s $PLAYWRIGHT_NODE_MODULES node_modules`, then `import { chromium } from "playwright"`. No `executablePath` is needed.
      '';
    };
  };

  services.easyeffects = {
    enable = true;
    preset = "default";
  };

  services.rex = {
    enable = true;
    tailscale = {
      enable = true;
      hostname = "rex-${hostname}";
    };
  };

  home = {
    inherit stateVersion username;
    homeDirectory = home;

    sessionVariables = let
      browsers = pkgs.playwright-driver.browsers;
      chromium-rev =
        (builtins.head (builtins.filter (x: x.name == "chromium")
            (builtins.fromJSON (builtins.readFile "${pkgs.playwright-driver}/browsers.json")).browsers)).revision;
    in {
      PLAYWRIGHT_BROWSERS_PATH = "${browsers}";
      PLAYWRIGHT_MCP_EXECUTABLE_PATH = "${browsers}/chromium-${chromium-rev}/chrome-linux64/chrome";
      PLAYWRIGHT_NODE_MODULES = "${pkgs.playwright-test}/lib/node_modules";
      PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS = "1";
      PLAYWRIGHT_HOST_PLATFORM_OVERRIDE = "ubuntu-24.04";
    };

    packages =
      builtins.concatLists (builtins.attrValues (import ./packages.nix pkgs));

    file = {
      ".gitconfig".source = "${dotfiles}/git/gitconfig";
      ".gitattributes".source = "${dotfiles}/git/gitattributes";
      ".gitconfig-garage".source = "${dotfiles}/git/gitconfig-garage";
      ".gitconfig-opencreek".source = "${dotfiles}/git/gitconfig-opencreek";
      ".gitignore".source = "${dotfiles}/git/gitignore";
      ".git-scripts".source = "${dotfiles}/git/scripts";
      ".cargo/config.toml".source = "${dotfiles}/cargo/config.toml";
      ".tmux.conf".source = "${dotfiles}/tmux/tmux.conf";
      ".pi/agent/settings.json".source = "${dotfiles}/pi/settings.json";
      ".pi/agent/keybindings.json".source = "${dotfiles}/pi/keybindings.json";
      ".pi/agent/extensions".source = "${dotfiles}/pi/extensions";
      ".omp/agent/themes".source = "${dotfiles}/omp/themes";
      ".omp/agent/extensions".source = "${dotfiles}/omp/extensions";
      ".omp/agent/config.yml".source = "${dotfiles}/omp/config.yml";
      ".claude/comment-rules.md".source = "${dotfiles}/claude/comment-rules.md";
      ".claude/skills/hunk-review" = {
        source = "${pkgs.hunk}/skills/hunk-review";
        recursive = true;
      };
      ".claude/skills/asd-ste100" = {
        source = inputs.asd-ste100-skill;
        recursive = true;
      };
    };

    activation.writableLinks = mkWritableLinks {
      ".claude/settings.json" = "claude/settings.json";
      # The rest of ~/.config/herdr-app is app-owned state, so only these are linked.
      ".config/herdr-app/settings.json" = "herdr/settings.json";
      ".config/herdr-app/keys.json" = "herdr/keys.json";
      # Herdr only sees edits behind a link it found at startup; `touch -h` the link to reload sooner.
      ".config/herdr-app/layouts/flat.json" = "herdr/layouts/flat.json";
      ".config/herdr-app/layouts/flat.svg" = "herdr/layouts/flat.svg";
      ".config/herdr-app/mods/flat-sidebar" = "herdr/mods/flat-sidebar";
      ".config/herdr-app/mods/flat-tabs" = "herdr/mods/flat-tabs";
    };

    # Rex Rune keeps its preferences in workspace.json alongside app state
    # (hosts, sessions, window size), so the declared keys are merged in rather
    # than linked. The app rewrites the file while it runs: quit it before
    # switching, or it saves over the merge.
    activation.rexRunePreferences = let
      workspace = "${config.xdg.configHome}/rex-rune/workspace.json";
    in
      lib.hm.dag.entryAfter ["writeBoundary"] ''
        if [[ ! -v DRY_RUN ]]; then
          mkdir -p "$(dirname "${workspace}")"
          if [ -s "${workspace}" ]; then
            tmp="$(mktemp "${workspace}.XXXXXX")"
            if ${lib.getExe pkgs.jq} -s '.[0] * .[1]' "${workspace}" ${./config/rex-rune/preferences.json} > "$tmp"; then
              mv "$tmp" "${workspace}"
            else
              rm -f "$tmp"
              warnEcho "Could not merge Rex Rune preferences into ${workspace}"
            fi
          else
            install -m 644 ${./config/rex-rune/preferences.json} "${workspace}"
          fi
        fi
      '';

    activation.animationsDevSkills = lib.hm.dag.entryAfter ["linkGeneration"] ''
      if [ ! -e "${home}/.claude/skills/animate" ] || [ ! -e "${home}/.agents/skills/animate" ]; then
        run ${lib.getExe pkgs.animations-dev-skills} \
          || warnEcho "Could not install the animations.dev skills, run animations-dev-skills to retry"
      fi
    '';

    # Compiles the custom themes in config/bat/themes, which delta reads too.
    activation.batCache = lib.hm.dag.entryAfter ["linkGeneration"] ''
      run ${lib.getExe pkgs.bat} cache --build
    '';

    pointerCursor = {
      enable = true;
      gtk.enable = true;
      name = "Bibata-Modern-Classic";
      package = pkgs.bibata-cursors;
      size = 24;
    };
  };

  xdg = {
    configFile = {
      "host".source = hostDotfiles;
      "scripts".source = "${dotfiles}/scripts";
      "bat".source = "${dotfiles}/bat";
      "nvim".source = "${dotfiles}/nvim";
      "zsh".source = "${dotfiles}/zsh";
      "kitty".source = "${dotfiles}/kitty";
      "ghostty".source = "${dotfiles}/ghostty";
      "zellij".source = "${dotfiles}/zellij";
      "starship.toml".source = "${dotfiles}/starship/starship.toml";
      "sway".source = "${dotfiles}/sway";
      "niri".source = "${dotfiles}/niri";
      "tealdeer".source = "${dotfiles}/tealdeer";
      "mako".source = "${dotfiles}/mako";
      "lazygit/config.yml".source = "${dotfiles}/lazygit/config.yml";
      # Hunk saves view preferences back into this file, which writes through to the repo.
      "hunk/config.toml".source = "${dotfiles}/hunk/config.toml";
      "btop/btop.conf".source = "${dotfiles}/btop/btop.conf";
      "btop/themes".source = "${dotfiles}/btop/themes";
      "direnv/direnv.toml".source = "${dotfiles}/direnv/direnv.toml";
      "pnpm/rc".source = "${dotfiles}/pnpm/rc";
      "zed".source = "${dotfiles}/zed";
      "herdr-app/themes/cozynight.json".source = "${dotfiles}/herdr/themes/cozynight.json";
      # Linked directly rather than through programs.rex.config, which would
      # copy it into the store. Apply edits with `rex config reload`.
      "rex/init.lua".source = "${dotfiles}/rex/init.lua";
      # The rest of ~/.config/rex-rune is app-owned; preferences are merged by
      # the rexRunePreferences activation step.
      "rex-rune/themes/cozynight.json".source = "${dotfiles}/rex-rune/themes/cozynight.json";
      "xkb".source = "${dotfiles}/xkb";
      "xdg-desktop-portal".source = "${dotfiles}/xdg-desktop-portal";
      "launch/config.toml".source = "${hostDotfiles}/launch/config.toml";
      "launch/profile.webp".source = "${dotfiles}/launch/profile.webp";
      "ccstatusline/settings.json".source = "${dotfiles}/claude/ccstatusline.json";
      "atuin".source = "${dotfiles}/atuin";
      "easyeffects/input/default.json".source = "${dotfiles}/easyeffects/input/default.json";

      # Read by the systemd user manager → niri and everything it spawns.
      "environment.d/90-gtk-pixbuf-loaders.conf".text = ''
        GDK_PIXBUF_MODULE_FILE=${gdkPixbufLoaders}
      '';
    };

    # Referenced by the zjstatus plugin alias in config/zellij/config.kdl.
    dataFile."zellij/plugins/zjstatus.wasm".source = pkgs.fetchurl {
      url = "https://github.com/dj95/zjstatus/releases/download/v0.25.0/zjstatus.wasm";
      hash = "sha256-KCzqshnlbhkIyfrDOQckH+bD4e99hfqrPl9DjO+HuP4=";
    };

    systemDirs.data = [gsettingsDatadir gtk3Datadir];
  };

  gtk = {
    enable = true;
    theme = {
      name = "Orchis-Dark";
      package = pkgs.orchis-theme.override {border-radius = 4;};
    };
    cursorTheme.name = "Bibata-Modern-Classic";
    iconTheme = {
      name = "Qogir-Dark";
      package = pkgs.qogir-icon-theme;
    };

    gtk3.extraConfig = {
      gtk-application-prefer-dark-theme = 1;
      gtk-decoration-layout = ":menu";
    };

    gtk4.theme = config.gtk.theme;
    gtk4.extraConfig = {
      gtk-application-prefer-dark-theme = 1;
      gtk-decoration-layout = ":menu";
    };
  };

  # Disable appmenu for gtk applications
  dconf.settings."org/gnome/desktop/wm/preferences".button-layout = "appmenu:none";
}
