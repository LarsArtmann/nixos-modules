# WiFi standby failover — carrier-based default-route guard for a static-IP
# ethernet interface.
#
# PROBLEM (why a desktop with connected WiFi still loses connectivity when the
# ethernet cable is pulled): the ethernet default route is STATIC (metric 0,
# set by networking.interfaces). The kernel does NOT remove routes on carrier
# loss — only on admin down. With the cable out, the metric-0 default stays in
# the table and blackholes ALL traffic while the NetworkManager WiFi route
# (metric 100) sits idle. NetworkManager cannot help: the primary interface is
# deliberately unmanaged (static IP stability for services).
#
# SOLUTION: a tiny daemon watches /sys/class/net/<primary>/carrier. On carrier
# loss it deletes the pinned ethernet default routes (v4+v6) — the NM fallback
# route takes over instantly. On carrier return it re-adds `default via
# <gateway> dev <primary>` (metric 0 beats the fallback's metric 100 again).
# The fallback route is NEVER touched — it stays up as hot standby.
#
# SECOND TRIGGER (opt-in, reachabilityCheck): an ISP outage leaves the cable
# link up, so carrier never fires and the pinned route keeps blackholing the
# box. With the check enabled the daemon also pings a set of targets out of
# the PRIMARY interface every intervalSeconds. When none of them answers for
# failoverAfterSeconds AND the fallback path answers in the same round, the
# pinned default is DEMOTED (same gateway, demoteMetric) instead of deleted:
# ordinary traffic takes the fallback, device-bound probes keep testing the
# primary, and the route is promoted back after failbackAfterSeconds of
# consecutive answers. Strict standby, never ECMP (the fallback is a metered
# hotspot). Fallback traffic is measured, never capped: fallbackUsageAlertBytes
# and alertCommand carry the figures to the consumer; when neither path works
# nothing is rerouted and an outage alert says so.
#
# Two consequences live in the config below. Both probes need LOOSE
# reverse-path filtering on the interface they arrive on (strict rp_filter
# drops every reply that enters through the interface without the best default
# route), so enabling the check sets it on both interfaces. And the evidence
# rule is the same at a daemon start as mid-run, only shorter: three silent
# rounds instead of a whole failover window, because a deploy restarts this
# unit during outages too.
#
# Fleet integrations (service registry entries, monitoring wiring) are
# consumer-side: import this module and layer them at the delegation site.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.wifi-failover;
  inherit (lib) mkEnableOption mkOption types;
  inherit
    (import ../../lib lib)
    harden
    serviceDefaults
    onFailure
    ;

  # Gateway resolution order: explicit option → networking.defaultGateway
  # (string or { address = ...; } form) → null (assertion fails at eval).
  resolvedGateway =
    if cfg.gateway != null
    then cfg.gateway
    else if config.networking.defaultGateway == null
    then null
    else if builtins.isString config.networking.defaultGateway
    then config.networking.defaultGateway
    else config.networking.defaultGateway.address or null;

  primaryDevice = "sys-subsystem-net-devices-${cfg.ethernetInterface}.device";

  wifiFailoverScript = pkgs.writeShellApplication {
    name = "wifi-failover-watch";
    runtimeInputs = [
      pkgs.iproute2
      pkgs.gnugrep
      pkgs.coreutils
      pkgs.iputils
    ];
    text = builtins.readFile ./watch.sh;
  };
in {
  options.services.wifi-failover = {
    enable = mkEnableOption "standby failover from static ethernet to a WiFi fallback (cable carrier trigger, plus an opt-in uplink reachability check)";

    ethernetInterface = mkOption {
      type = types.nonEmptyStr;
      default = "eno1";
      description = "Primary ethernet interface (static IP, NixOS-managed)";
    };

    fallbackInterface = mkOption {
      type = types.nonEmptyStr;
      default = "wlan0";
      description = "WiFi fallback interface (NetworkManager-managed hot standby)";
    };

    gateway = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        IPv4 gateway re-added on carrier return for the primary default
        route. When null, derives from networking.defaultGateway (string or
        address attribute form); enabling without either resolution fails
        at eval time with a pointed message.
      '';
    };

    pollIntervalSeconds = mkOption {
      type = types.ints.positive;
      default = 1;
      description = "Seconds between carrier checks (cable pull is detected within one poll)";
    };

    trustFallbackInterface = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Add the fallback interface to networking.firewall.trustedInterfaces so
        LAN-equivalent service access survives failover (the fallback is the
        user's own hotspot — same trust model as the LAN). Disable to keep it
        filtered down to the globally allowed ports.
      '';
    };

    reachabilityCheck = {
      enable = mkEnableOption "the uplink reachability trigger (fail over on a dead ISP while the cable stays linked)";

      targets = mkOption {
        type = types.nonEmptyListOf types.str;
        default = ["1.1.1.1" "9.9.9.9"];
        description = ''
          IPv4 anycast addresses pinged through the primary interface. The
          uplink counts as reachable when ANY of them answers, so two
          independent operators make a single-target outage invisible.
        '';
      };

      intervalSeconds = mkOption {
        type = types.ints.positive;
        default = 5;
        description = "Seconds between reachability rounds while the carrier is up.";
      };

      failoverAfterSeconds = mkOption {
        type = types.ints.positive;
        default = 30;
        description = ''
          Seconds of continuous silence from every target before the primary
          route is demoted. Must cover at least two rounds (asserted): the
          retired dual-wan probe failed over on 2x 2s blips. The FIRST window
          after a daemon start is shorter, two probe intervals, because every
          deploy restarts the unit; one silent round still never fails over.
        '';
      };

      failbackAfterSeconds = mkOption {
        type = types.ints.positive;
        default = 120;
        description = "Seconds of continuous answers from the primary before its route is promoted back.";
      };

      probeTimeoutSeconds = mkOption {
        type = types.ints.positive;
        default = 2;
        description = "Seconds each ping waits for its reply before the target counts as silent.";
      };

      demoteMetric = mkOption {
        type = types.ints.positive;
        default = 10000;
        description = ''
          Metric of the demoted copy of the primary default route. It must
          lose against the fallback route (NetworkManager gives WiFi 100) and
          win against nothing else; asserted to be at least 1000.
        '';
      };
    };

    fallbackUsageAlertBytes = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = ''
        Re-emit a FALLBACK USAGE journal marker and a usage alert each time
        the fallback has carried this many more bytes. Measurement only, no
        cap is ever enforced. null disables the periodic alerts (the
        per-episode total is still logged).
      '';
    };

    alertCommand = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Executable run as `<alertCommand> <event> <summary> <body>`:
        failover (the fallback became the active default), usage (see
        fallbackUsageAlertBytes), restore (the primary route is back),
        fallback-lost (no usable default route is left), outage (neither
        path reaches the internet; repeated every 30 minutes) and
        outage-over (the uplink answers again after an outage).
        Best-effort: a failing command is logged and a hanging one is cut
        off after ten seconds; neither stops the daemon. Reaching a desktop
        session from this root system unit needs the machined user bus
        proxy, which is the consumer's concern (fleet integrations are
        consumer-side).
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # Both probes need LOOSE reverse-path filtering on the interface they
    # arrive on. Strict mode (rp_filter 1) drops every reply that enters
    # through the interface that does not hold the best default route: the
    # fallback can never be verified while the primary is pinned, and the
    # demoted primary can never be probed back. Loose mode still validates
    # the source against the routing table, just not against the arrival
    # interface. The kernel uses the LARGER of the all and the per-interface
    # value, so a strict host stays strict on every other interface. systemd
    # applies the per-interface entry when the interface appears (its udev
    # rules run systemd-sysctl on every net device add).
    boot.kernel.sysctl = lib.mkIf cfg.reachabilityCheck.enable {
      "net.ipv4.conf.${cfg.ethernetInterface}.rp_filter" = 2;
      "net.ipv4.conf.${cfg.fallbackInterface}.rp_filter" = 2;
    };

    assertions = [
      {
        assertion = resolvedGateway != null;
        message = ''
          services.wifi-failover needs a gateway: set services.wifi-failover.gateway
          explicitly or provide networking.defaultGateway.
        '';
      }
      {
        # `or false`: an isolated eval of this module alone has no dual-wan
        # module imported — the option tree simply lacks the attribute.
        assertion = !(cfg.enable && (config.services.dual-wan.enable or false));
        message = ''
          services.wifi-failover conflicts with services.dual-wan — both manage
          the ${cfg.ethernetInterface}/fallback default route. dual-wan is
          probe-based ECMP+MPTCP (active-active), wifi-failover is standby
          (active-passive, one default route at a time). Enable exactly one.
        '';
      }
      {
        assertion =
          !cfg.reachabilityCheck.enable
          || cfg.reachabilityCheck.failoverAfterSeconds >= 2 * cfg.reachabilityCheck.intervalSeconds;
        message = ''
          services.wifi-failover.reachabilityCheck: failoverAfterSeconds
          (${toString cfg.reachabilityCheck.failoverAfterSeconds}) must cover at least two
          probe rounds (2 x intervalSeconds =
          ${toString (2 * cfg.reachabilityCheck.intervalSeconds)}). One missed
          round must never fail over: the dual-wan probe failed over on 2x 2s
          blips and was disabled for it.
        '';
      }
      {
        assertion =
          !cfg.reachabilityCheck.enable
          || cfg.reachabilityCheck.failbackAfterSeconds >= cfg.reachabilityCheck.intervalSeconds;
        message = ''
          services.wifi-failover.reachabilityCheck: failbackAfterSeconds
          (${toString cfg.reachabilityCheck.failbackAfterSeconds}) must be at least one probe
          round (intervalSeconds =
          ${toString cfg.reachabilityCheck.intervalSeconds}).
        '';
      }
      {
        assertion = !cfg.reachabilityCheck.enable || cfg.reachabilityCheck.demoteMetric >= 1000;
        message = ''
          services.wifi-failover.reachabilityCheck: demoteMetric
          (${toString cfg.reachabilityCheck.demoteMetric}) must be at least 1000 so the demoted
          primary route loses against the fallback route (NetworkManager gives
          WiFi metric 100).
        '';
      }
    ];

    networking.firewall.trustedInterfaces = lib.optionals cfg.trustFallbackInterface [
      cfg.fallbackInterface
    ];

    systemd.services.wifi-failover = {
      description = "WiFi standby failover — ${cfg.ethernetInterface} default-route guard (${
        if cfg.reachabilityCheck.enable
        then "carrier + uplink reachability"
        else "carrier"
      })";
      wantedBy = ["multi-user.target"];
      after = [
        primaryDevice
        "network.target"
      ];
      wants = [
        primaryDevice
        "network.target"
      ];
      inherit onFailure;
      startLimitBurst = 5;
      startLimitIntervalSec = 300;
      serviceConfig = lib.mkMerge [
        {
          Type = "simple";
          Environment = [
            "ENO1_IF=${cfg.ethernetInterface}"
            "FALLBACK_IF=${cfg.fallbackInterface}"
            "GW=${
              if resolvedGateway == null
              then "<unset: services.wifi-failover.gateway or networking.defaultGateway>"
              else resolvedGateway
            }"
            "POLL_INTERVAL=${toString cfg.pollIntervalSeconds}"
            "PROBE_ENABLED=${
              if cfg.reachabilityCheck.enable
              then "1"
              else "0"
            }"
            "PROBE_TARGETS=${lib.concatStringsSep "," cfg.reachabilityCheck.targets}"
            "PROBE_INTERVAL=${toString cfg.reachabilityCheck.intervalSeconds}"
            "PROBE_FAILOVER_AFTER=${toString cfg.reachabilityCheck.failoverAfterSeconds}"
            "PROBE_FAILBACK_AFTER=${toString cfg.reachabilityCheck.failbackAfterSeconds}"
            "PROBE_TIMEOUT=${toString cfg.reachabilityCheck.probeTimeoutSeconds}"
            "DEMOTE_METRIC=${toString cfg.reachabilityCheck.demoteMetric}"
            "USAGE_ALERT_BYTES=${
              if cfg.fallbackUsageAlertBytes == null
              then ""
              else toString cfg.fallbackUsageAlertBytes
            }"
            "ALERT_COMMAND=${
              if cfg.alertCommand == null
              then ""
              else toString cfg.alertCommand
            }"
          ];
          ExecStart = lib.getExe wifiFailoverScript;
        }
        (harden {
          ProtectHome = false;
          # CAP_NET_RAW opens the reachability probe's raw ICMP socket
          # (`ping -I <iface>` binds it to the device).
          CapabilityBoundingSet =
            if cfg.reachabilityCheck.enable
            then "CAP_NET_ADMIN CAP_NET_RAW"
            else "CAP_NET_ADMIN";
          NoNewPrivileges = false;
          MemoryMax = "64M";
        })
        (serviceDefaults {})
      ];
    };
  };
}
