# State-machine regression for the wifi-failover watch daemon
# (modules/wifi-failover/watch.sh) -> checks.*.wifi-failover-state-machine.
#
# WHY next to the VM test: tests/wifi-failover.nix proves the daemon against a
# real kernel and costs minutes per run, x86_64 only. This check runs the SAME
# watch.sh text against mocked `ip` and `ping` in a plain sandbox, so every
# route decision, journal marker, alert event and the set-e survival of the
# loop are proven in about a minute on every system, in CI. Its failure marker
# ("wifi-failover-state-machine: FAIL") is what tests/negative/ requires for
# the watch.sh mutation legs. Scenario list and topology:
# tests/wifi-failover-state-machine/run.sh.
#
# The daemon reads carrier and byte counters under /sys/class/net; the sandbox
# serves them from a directory, so that path prefix is the ONLY text change.
# Everything else in watch.sh runs verbatim.
{
  lib,
  pkgs,
  module,
}: let
  harness = ./wifi-failover-state-machine;
  tools = [
    pkgs.bash
    pkgs.coreutils
    pkgs.gnugrep
  ];
  mock = name: file:
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs = tools;
      text = builtins.readFile (harness + "/${file}");
    };
  mockIp = mock "ip" "mock-ip.sh";
  mockPing = mock "ping" "mock-ping.sh";
  alertSink = mock "wifi-failover-alert-sink" "alert-sink.sh";
  # The harness is only honest if every sysfs read went through the
  # redirection: a new absolute /sys/class/net read in watch.sh must fail
  # here, not read the build machine's interfaces.
  redirectedText = builtins.replaceStrings ["/sys/class/net/"] ["\${WFSM_SYSFS}/class/net/"] (builtins.readFile (module + "/watch.sh"));
  redirectedAll =
    assert lib.hasInfix "\${WFSM_SYSFS}/class/net/" redirectedText;
    assert !(lib.hasInfix "/sys/class/net/" redirectedText);
    redirectedText;
  sandboxedWatch = pkgs.writeText "wifi-failover-watch.sh" redirectedAll;
  driver = pkgs.writeShellApplication {
    name = "wifi-failover-state-machine";
    runtimeInputs =
      tools
      ++ [
        mockIp
        mockPing
        alertSink
      ];
    text = builtins.readFile (harness + "/run.sh");
  };
in
  pkgs.runCommand "wifi-failover-state-machine" {
    WFSM_WATCH = sandboxedWatch;
    WFSM_ALERT_COMMAND = "${alertSink}/bin/wifi-failover-alert-sink";
  } ''
    ${driver}/bin/wifi-failover-state-machine
    touch $out
  ''
