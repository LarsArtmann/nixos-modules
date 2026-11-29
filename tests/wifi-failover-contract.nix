# Eval-contract check for the wifi-failover module: a fixture host with the
# service enabled and an explicit gateway must (a) evaluate fully (the
# gateway-resolution, dual-wan-conflict and reachability assertions travel
# with it), and (b) render the wiring the failover contract needs: GW/IF
# environment injection into the watch daemon, the fallback interface trusted,
# and the multi-user target pull-in. A second fixture enables the opt-in
# uplink reachability trigger and pins its wiring: the probe environment, the
# raw-socket capability (`ping -I <iface>`), the usage alert cadence and the
# alert hook. The VM leg (tests/wifi-failover.nix) proves the runtime failover
# behavior; this check makes the eval-observable clauses cheap so the
# fail-on-bug-shape legs in tests/negative/ can mutate-and-prove them
# (gateway-null, dual-wan-conflict, failover-window-too-short,
# demote-metric-too-low).
{
  lib,
  pkgs,
  module,
}: let
  # Stand-in for the fleet's dual-wan module (which lives SystemNix-side and
  # is NOT part of this collection): declares just enough option surface for
  # the conflict assertion to be exercisable. The negative harness flips
  # dualWanEnabled to true and expects the module assertion to throw.
  dualWanEnabled = false;
  dualWanStub = {
    options.services.dual-wan.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Stub stand-in for the SystemNix dual-wan module's enable flag (conflict-test only).";
    };
    config.services.dual-wan.enable = dualWanEnabled;
  };

  # Minimal bootable skeleton so the base module set's own assertions pass;
  # irrelevant to the contract under test.
  bootSkeleton = {
    fileSystems."/" = {
      device = "/dev/vda1";
      fsType = "ext4";
    };
    boot.loader.grub.devices = ["nodev"];
  };

  # Reachability settings under test. Each value sits on its own line so
  # tests/negative/ can mutate exactly one of them into an invalid shape.
  probeInterval = 5;
  probeFailoverAfter = 30;
  probeFailbackAfter = 120;
  probeDemoteMetric = 10000;
  usageAlertBytes = 5000000000;

  alertSink = pkgs.writeShellApplication {
    name = "wifi-failover-alert-sink";
    text = ''
      printf '%s|%s|%s\n' "$1" "$2" "$3" >> /run/wifi-failover-alerts.log
    '';
  };

  # One helper, two fixture hosts: the carrier-only defaults, and the
  # reachability trigger enabled with usage alerts and an alert hook.
  evalWith =
    settings:
    lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        module
        dualWanStub
        (bootSkeleton // {services.wifi-failover = {enable = true;} // settings;})
      ];
    };

  # Evaluating config.assertions forces every module assertion — the
  # gateway-resolution, dual-wan-conflict and reachability assertions throw
  # here with THEIR messages BEFORE any pin below, so the negative harness
  # greps (gateway-null, dual-wan-conflict, failover-window-too-short,
  # demote-metric-too-low) match the module's own words. (The earlier variant
  # forced system.build.toplevel.drvPath into the contract string and
  # derivation env; a .drv-path string context cannot be realized on a fresh
  # store — the CI first-run failure, run 43336330142.)
  failedAssertions =
    eval: map (a: a.message) (lib.filter (a: !a.assertion) eval.config.assertions);
  serviceOf = eval: eval.config.systemd.services.wifi-failover;
  envOf = eval: (serviceOf eval).serviceConfig.Environment;
  # The capability set renders as a list (or a space-separated string before
  # normalization); flatten either into one searchable line.
  capsOf =
    eval:
    lib.concatStringsSep " " (
      map toString (lib.toList (serviceOf eval).serviceConfig.CapabilityBoundingSet)
    );

  # Pins are NAMED clauses in a list, not a hand-nested throwIfNot chain:
  # allHold throws naming every clause that failed, so a negative-harness
  # marker is exactly the clause a mutation broke (and nobody counts parens).
  clause = name: ok: {inherit name ok;};
  allHold =
    label: clauses:
    let
      failed = map (c: c.name) (lib.filter (c: !c.ok) clauses);
    in
      if failed == []
      then true
      else
        throw
        "wifi-failover contract (${label}) failed:
  ${lib.concatStringsSep "\n  " failed}";

  eval = evalWith {gateway = "192.168.9.1";};
  svc = serviceOf eval;
  env = envOf eval;

  carrierOnlyClauses = [
    (
      clause
      "the resolved gateway must be injected as the GW environment variable (the daemon re-adds the primary route via it)"
      (builtins.any (e: lib.hasPrefix "GW=192.168.9.1" e) env)
    )
    (clause "the primary interface env var must reflect ethernetInterface" (builtins.any (e: e == "ENO1_IF=eno1") env))
    (clause "the fallback interface env var must reflect fallbackInterface" (builtins.any (e: e == "FALLBACK_IF=wlan0") env))
    (clause "the poll interval env var must be present" (builtins.any (e: lib.hasPrefix "POLL_INTERVAL=" e) env))
    (clause "the fallback interface must be trusted by default (LAN-equivalent trust model)" (builtins.elem "wlan0" eval.config.networking.firewall.trustedInterfaces))
    (clause "the unit must be wanted by multi-user.target" (builtins.elem "multi-user.target" svc.wantedBy))
    (clause "ExecStart must run the packaged watch daemon" (lib.hasSuffix "bin/wifi-failover-watch" (builtins.toString svc.serviceConfig.ExecStart)))
    (clause "without reachabilityCheck the probe must be disabled (carrier-only is the default stance)" (builtins.elem "PROBE_ENABLED=0" env))
    (clause "the raw-socket capability must be granted only when the reachability probe is enabled" (!(lib.hasInfix "CAP_NET_RAW" (capsOf eval))))
    (clause "carrier-only mode must leave reverse-path filtering alone" (!(eval.config.boot.kernelSysctl ? "net.ipv4.conf.eno1.rp_filter")))
  ];

  evalProbe =
    evalWith {
      gateway = "192.168.9.1";
      reachabilityCheck = {
        enable = true;
        intervalSeconds = probeInterval;
        failoverAfterSeconds = probeFailoverAfter;
        failbackAfterSeconds = probeFailbackAfter;
        demoteMetric = probeDemoteMetric;
      };
      fallbackUsageAlertBytes = usageAlertBytes;
      # The option is the EXECUTABLE path, not the package root.
      alertCommand = "${alertSink}/bin/wifi-failover-alert-sink";
    };
  envProbe = envOf evalProbe;
  sysctlProbe = evalProbe.config.boot.kernelSysctl;

  reachabilityClauses = [
    (clause "reachabilityCheck.enable must turn the probe on in the daemon environment" (builtins.elem "PROBE_ENABLED=1" envProbe))
    (clause "the probe targets must reach the daemon as a comma-separated list" (builtins.elem "PROBE_TARGETS=1.1.1.1,9.9.9.9" envProbe))
    (clause "the probe interval env var must reflect intervalSeconds" (builtins.elem "PROBE_INTERVAL=${toString probeInterval}" envProbe))
    (clause "the failover window env var must reflect failoverAfterSeconds" (builtins.elem "PROBE_FAILOVER_AFTER=${toString probeFailoverAfter}" envProbe))
    (clause "the failback window env var must reflect failbackAfterSeconds" (builtins.elem "PROBE_FAILBACK_AFTER=${toString probeFailbackAfter}" envProbe))
    (clause "each ping must wait probeTimeoutSeconds for its reply" (builtins.elem "PROBE_TIMEOUT=2" envProbe))
    (clause "the demote metric env var must reflect demoteMetric" (builtins.elem "DEMOTE_METRIC=${toString probeDemoteMetric}" envProbe))
    (clause "the usage alert cadence env var must reflect fallbackUsageAlertBytes" (builtins.elem "USAGE_ALERT_BYTES=${toString usageAlertBytes}" envProbe))
    (
      clause "the alert hook path must reach the daemon environment as the EXECUTABLE, not the package root"
      (builtins.any (e: lib.hasPrefix "ALERT_COMMAND=" e && lib.hasSuffix "bin/wifi-failover-alert-sink" e) envProbe)
    )
    (clause "the reachability probe needs CAP_NET_RAW (ping -I <iface> opens a raw socket)" (lib.hasInfix "CAP_NET_RAW" (capsOf evalProbe)))
    (clause "the reachability probes need loose reverse-path filtering on the primary interface (rp_filter 2)" (sysctlProbe."net.ipv4.conf.eno1.rp_filter" or null == 2))
    (clause "the reachability probes need loose reverse-path filtering on the fallback interface (rp_filter 2)" (sysctlProbe."net.ipv4.conf.wlan0.rp_filter" or null == 2))
  ];

  contract =
    if failedAssertions eval != []
    then throw "wifi-failover contract: module assertions failed:\n${lib.concatStringsSep "\n" (failedAssertions eval)}"
    else if (failedAssertions evalProbe) != []
    then throw "wifi-failover contract: module assertions failed:\n${lib.concatStringsSep "\n" (failedAssertions evalProbe)}"
    else
      builtins.toJSON {
        carrierOnly = allHold "carrier-only fixture" carrierOnlyClauses;
        reachability = allHold "reachability fixture" reachabilityClauses;
        environment = env;
        environmentProbe = envProbe;
        trustedInterfaces = eval.config.networking.firewall.trustedInterfaces;
        inherit (svc) wantedBy;
        execStart = builtins.toString svc.serviceConfig.ExecStart;
        capabilities = capsOf evalProbe;
      };
in
  pkgs.runCommand "wifi-failover-contract" {
    inherit contract;
    passAsFile = ["contract"];
  } ''
    cp "$contractPath" $out
    echo "wifi-failover-contract: fixture hosts evaluate; contract pinned" >&2
  ''
