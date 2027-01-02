{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkMerge mkOption types;

  cfg = config.services.pia-vpn;

  netnsUnit = "netns-${cfg.namespace}.service";
  netnsPath = "/run/netns/${cfg.namespace}";
  resolvConf = "netns/${cfg.namespace}/resolv.conf";
  resolvedDir = "/run/systemd/resolve";
  ip = "${pkgs.iproute2}/bin/ip";

  tunnel = pkgs.writeShellApplication {
    name = "pia-vpn";
    runtimeInputs = with pkgs; [coreutils curl gawk iproute2 jq wireguard-tools];
    text = builtins.readFile ./pia-vpn.sh;
  };

  portHook = pkgs.writeShellScript "pia-vpn-port-hook" cfg.portForward.script;
in {
  options.services.pia-vpn = {
    enable = mkEnableOption "a Private Internet Access WireGuard tunnel inside a network namespace";

    certificateFile = mkOption {
      type = types.path;
      description = ''
        CA certificate of the Private Internet Access servers, published as
        `ca.rsa.4096.crt`.
      '';
    };

    environmentFile = mkOption {
      type = types.path;
      description = ''
        Environment file defining `PIA_USER` and `PIA_PASS`.
      '';
    };

    namespace = mkOption {
      type = types.str;
      default = "pia";
      description = ''
        Network namespace holding the tunnel. Its only route to the outside
        is the WireGuard interface.
      '';
    };

    interface = mkOption {
      type = types.str;
      default = "wg0";
      description = ''
        Name of the WireGuard interface inside the namespace.
      '';
    };

    regions = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["de-frankfurt" "de_berlin"];
      description = ''
        Region ids in order of preference. The tunnel connects to the first
        one that offers a WireGuard server. When none of them does or the
        list is empty, it connects to the region with the lowest latency
        among those hosted in the country they are named after. See
        <https://serverlist.piaservers.net/vpninfo/servers/v6>.
      '';
    };

    maxLatency = mkOption {
      type = types.float;
      default = 0.1;
      description = ''
        Connect timeout in seconds when probing for the region with the
        lowest latency.
      '';
    };

    dns = mkOption {
      type = types.listOf types.str;
      default = ["10.0.0.243"];
      description = ''
        Nameservers used inside the namespace.
      '';
    };

    confinedServices = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["transmission"];
      description = ''
        Names of systemd services that run inside the namespace, with all
        of their traffic and DNS lookups going through the tunnel.
      '';
    };

    portForward = {
      enable = mkEnableOption "port forwarding through the tunnel";

      script = mkOption {
        type = types.lines;
        default = "";
        description = ''
          Shell commands run inside the namespace every 30 seconds while a
          port is forwarded, with `$port` set to the port.
        '';
      };
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.confinedServices == [] || config.services.resolved.enable;
        message = "services.pia-vpn.confinedServices replaces systemd-resolved's stub resolv.conf and needs services.resolved.enable.";
      }
    ];

    boot.kernelModules = ["wireguard"];

    environment.etc.${resolvConf}.text = lib.concatMapStrings (server: "nameserver ${server}\n") cfg.dns;

    systemd.services = mkMerge [
      (lib.genAttrs cfg.confinedServices (_: {
        bindsTo = [netnsUnit];
        after = [netnsUnit];
        serviceConfig = {
          NetworkNamespacePath = netnsPath;
          # systemd-resolved renames a new file over the one /etc/resolv.conf
          # points at, which detaches a bind mount placed on that file.
          TemporaryFileSystem = ["${resolvedDir}:ro"];
          BindReadOnlyPaths = ["/etc/${resolvConf}:${resolvedDir}/stub-resolv.conf"];
          # glibc resolves hostnames through the nscd socket when it is
          # reachable, which answers from the host's network namespace.
          InaccessiblePaths = ["-/run/nscd"];
        };
      }))

      {
        "netns-${cfg.namespace}" = {
          description = "Network namespace ${cfg.namespace}";
          restartIfChanged = false;
          stopIfChanged = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = [
              "${pkgs.bash}/bin/sh -c '[ -e ${netnsPath} ] || ${ip} netns add ${cfg.namespace}'"
              "${ip} -n ${cfg.namespace} link set lo up"
            ];
            ExecStop = "${ip} netns delete ${cfg.namespace}";
          };
        };

        pia-vpn = {
          description = "Private Internet Access tunnel in network namespace ${cfg.namespace}";
          wantedBy = ["multi-user.target"];
          wants = ["network-online.target"];
          after = ["network-online.target" netnsUnit];
          bindsTo = [netnsUnit];
          unitConfig.StartLimitIntervalSec = 0;

          environment = {
            PIA_CA_CERT = "${cfg.certificateFile}";
            PIA_NETNS = cfg.namespace;
            PIA_INTERFACE = cfg.interface;
            PIA_REGIONS = lib.concatStringsSep " " cfg.regions;
            PIA_MAX_LATENCY = toString cfg.maxLatency;
            PIA_PORT_FORWARD =
              if cfg.portForward.enable
              then "1"
              else "0";
            PIA_PORT_HOOK = lib.optionalString (cfg.portForward.script != "") "${portHook}";
          };

          serviceConfig = {
            Type = "exec";
            ExecStart = lib.getExe tunnel;
            ExecStopPost = "-${ip} -n ${cfg.namespace} link delete ${cfg.interface}";
            EnvironmentFile = cfg.environmentFile;
            Restart = "always";
            RestartSec = 30;
          };
        };
      }
    ];
  };
}
