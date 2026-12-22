inputs: self: super: {
  serve = inputs.serve.packages.${self.stdenv.hostPlatform.system}.default;
  launch = inputs.launch.packages.${self.stdenv.hostPlatform.system}.default;
  ghostty = inputs.ghostty.packages.${self.stdenv.hostPlatform.system}.default;
  difftastic = inputs.difftastic.packages.${self.stdenv.hostPlatform.system}.default;
  amethyst-mod-manager = inputs.amethyst-mod-manager.packages.${self.stdenv.hostPlatform.system}.default;
  rex-rune = inputs.rex-rune.packages.${self.stdenv.hostPlatform.system}.default;
  hunk = inputs.hunk.packages.${self.stdenv.hostPlatform.system}.default;
  discord-phoenix = self.callPackage "${inputs.nixpkgs-discord-phoenix}/pkgs/by-name/di/discord-phoenix/package.nix" {};

  # Add our bundled npm packages
  npm-global = self.callPackage ./npm-global {};

  # pnpm has intermittent issues on ZFS when linking many files at once. We can
  # just try multiple times and wait until we succeed, but setting the
  # package-import-method to hardlink for packages with this issue works fine.
  #
  # https://github.com/pnpm/pnpm/issues/4161
  # https://github.com/pnpm/pnpm/issues/7024
  # https://github.com/pnpm/pnpm/issues/5803
  pnpm_10 =
    super.pnpm_10
    // {
      fetchDeps = args: let
        # Extract user-provided prePnpmInstall if any
        packagePreInstall = args.prePnpmInstall or "";

        # Hardlink all packages
        preInstall = ''
          echo "→ pnpm overlay: setting package-import-method to hardlink"
          pnpm config set package-import-method hardlink
        '';

        # Combine global and user-defined prePnpmInstall
        combinedPre = ''
          ${preInstall}
          ${packagePreInstall}
        '';
      in
        super.pnpm_10.fetchDeps (args // {prePnpmInstall = combinedPre;});

      configHook =
        super.makeSetupHook {
          name = "pnpm-config-hook";
          propagatedBuildInputs = [super.pnpm_10];
        } (super.writeScript "pnpm-config-hook.sh" ''
          local patched="$(cat ${super.pnpm_10.configHook}/nix-support/setup-hook \
            | sed '/pnpm config set store-dir/a pnpm config set package-import-method hardlink' \
          )"

          eval "$patched"
        '');
    };

  # Fonts not packaged in nixpkgs; see ./apps/fonts.nix
  # inherit (super.callPackage ./apps/fonts.nix {}) dm-sans satoshi;

  # Apps we package ourselves; see ./apps/.
  animations-dev-skills = self.callPackage ./apps/animations-dev-skills {};
  claude-comment-review = self.callPackage ./apps/claude-comment-review {};
  codelldb = self.callPackage ./apps/codelldb.nix {};
  dbdelve = self.callPackage ./apps/dbdelve.nix {};
  elegoo-slicer = self.callPackage ./apps/elegoo-slicer.nix {};
  herdr-app = self.callPackage ./apps/herdr-app.nix {};
  herdr-core = self.callPackage ./apps/herdr-core.nix {};

  # The Nerd Font patcher changes hhea descent/lineGap, shifting the baseline
  # up. This restores the original Iosevka Term values so glyphs sit correctly.
  nerd-fonts =
    super.nerd-fonts
    // {
      iosevka-term = super.nerd-fonts.iosevka-term.overrideAttrs (old: {
        nativeBuildInputs = (old.nativeBuildInputs or []) ++ [self.python3Packages.fonttools];
        postFixup =
          (old.postFixup or "")
          + ''
            find $out -name '*.ttf' | while read f; do
            python3 -c "
            from fontTools.ttLib import TTFont
            font = TTFont('$f')
            font['hhea'].descent = -215
            font['hhea'].lineGap = 70
            font.save('$f')
            "
            done
          '';
      });
    };

  # Add nix-ai-tools packages to pkgs
  llm-agents = inputs.llm-agents.packages.${self.stdenv.hostPlatform.system};
}
