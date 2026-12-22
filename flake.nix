{
  description = "system config";

  inputs = {
    nixpkgs.url = "nixpkgs/nixos-unstable";
    nixos-hardware.url = "github:NixOS/nixos-hardware/master";

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    neovim-nightly-overlay = {
      url = "github:nix-community/neovim-nightly-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixpkgs-wayland = {
      url = "github:nix-community/nixpkgs-wayland";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    llm-agents.url = "github:numtide/llm-agents.nix";

    serve = {
      url = "github:happenslol/serve";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    drive = {
      url = "git+ssh://git@github.com/happenslol/drive";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    amethyst-mod-manager = {
      url = "github:ChrisDKN/Amethyst-Mod-Manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    hunk = {
      url = "github:modem-dev/hunk";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    asd-ste100-skill = {
      url = "github:danyuchn/asd-ste100-skill";
      flake = false;
    };

    # Discord's native client from the open nixpkgs PR, pinned at its head
    # commit. Only the package files are used, built with our nixpkgs. Drop
    # this input and the overlay entry once the PR reaches nixos-unstable.
    # https://github.com/NixOS/nixpkgs/pull/600743
    nixpkgs-discord-phoenix = {
      url = "github:NixOS/nixpkgs/48984520cc0de1e0e14b2a598588c853f38cd891";
      flake = false;
    };

    rex = {
      url = "https://pkgs.superlogical.com/rex/nix/stable.tar.gz";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Intentionally not following nixpkgs: the build needs newer Rust/Zig and
    # the rex-rune cachix cache only hits with the upstream nixpkgs pin.
    rex-rune.url = "github:shuv1337/rex-rune";

    launch.url = "github:happenslol/launch";
    ghostty.url = "github:ghostty-org/ghostty";
    difftastic.url = "github:happenslol/difftastic/delta-ui";
  };

  outputs = inputs @ {
    nixpkgs,
    home-manager,
    nix-index-database,
    nixpkgs-wayland,
    neovim-nightly-overlay,
    sops-nix,
    ...
  }: let
    inherit (nixpkgs) lib;
    system = "x86_64-linux";
    username = "happens";

    overlays = [
      (import ./overlay.nix inputs)
      nixpkgs-wayland.overlay
      neovim-nightly-overlay.overlays.default
    ];

    pkgs = import nixpkgs {
      inherit system overlays;
      config = {
        allowUnfree = true;
        allowBroken = true;
      };
    };

    mkHost = {
      hostname,
      stateVersion,
    }: let
      specialArgs = {inherit inputs stateVersion hostname username system;};
    in (lib.nixosSystem {
      inherit system pkgs specialArgs;

      modules = [
        nix-index-database.nixosModules.nix-index
        sops-nix.nixosModules.sops
        inputs.launch.nixosModules.default
        inputs.drive.nixosModules.default
        ./modules/pia-vpn.nix
        ./system.nix
        (./. + "/hosts/${hostname}/hardware-configuration.nix")
        (./. + "/hosts/${hostname}/configuration.nix")

        home-manager.nixosModules.home-manager
        {
          home-manager = {
            useGlobalPkgs = true;
            useUserPackages = true;
            extraSpecialArgs = specialArgs;
            sharedModules = [inputs.rex.homeManagerModules.default];

            users.${username} = import ./home.nix;
          };
        }
      ];
    });
  in {
    nixosConfigurations = {
      mira = mkHost {
        hostname = "mira";
        stateVersion = "24.11";
      };
      roe2 = mkHost {
        hostname = "roe2";
        stateVersion = "24.11";
      };
      hei = mkHost {
        hostname = "hei";
        stateVersion = "24.11";
      };
    };

    devShells.${system} = import ./devshells.nix pkgs;
  };
}
