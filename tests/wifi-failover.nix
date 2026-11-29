# VM test for the WiFi standby failover route guard.
#
# Regression for the two "connected, still no internet" classes:
#   1. CABLE OUT (2026-09-06): kernel routes are NOT removed on carrier loss
#      (only on admin down), so the static metric-0 primary default blackholes
#      ALL traffic while the NetworkManager fallback route (metric 100) sits
#      unused.
#   2. ISP DEAD, CABLE IN (2026-11-29): the link stays up, so carrier never
#      fires and the pinned route keeps blackholing the box. The opt-in
#      reachability check demotes the pinned route and promotes it back once
#      the uplink answers again.
#
# Topology: the REAL daemon (the deployed ExecStart binary, in its hardened
# unit) against two veth pairs whose peers live in network namespaces that
# stand in for the uplinks:
#   isp    ethpeer   10.99.0.1/24  +  203.0.113.10/32 on lo   (the internet)
#   cell   wlanpeer  10.99.1.1/24  +  198.51.100.20/32 on lo  (the hotspot's
#          own internet: it answers, and it does NOT know 203.0.113.10)
#   main   ethfail   10.99.0.2/24  pinned `default via 10.99.0.1` (metric 0)
#          wlanfail  10.99.1.2/24  standby `default via 10.99.1.1 metric 100`
# The PEER's admin state is cable carrier (peer down = NO-CARRIER, admin stays
# up, route intact). "ISP dead" removes the internet address in the isp
# namespace: the gateway (10.99.0.1) keeps answering, only the internet is
# gone, exactly the state carrier alone cannot see.
#
# The node runs STRICT reverse-path filtering everywhere (rp_filter 1). Both
# probes need LOOSE mode on their own interface: the fallback's reply arrives
# on wlanfail while the primary default outranks it, the failback reply
# arrives on ethfail while the standby outranks it, and strict mode drops
# both. The module sets loose mode on exactly its two interfaces; this test
# proves that wins under a strict host, including for interfaces that appear
# after boot (udev applies the per-interface entry on net add).
#
# The node also refuses unprivileged ICMP echo sockets (ping_group_range):
# without the unit's CAP_NET_RAW, `ping -I <iface>` would otherwise leave
# through ping's datagram-socket fallback and the capability pin could not
# bite (the 2026-11-29 harness run passed with the capability stripped).
#
# Legs (each marker is asserted on the journal, the table and the hook):
#   boot tolerance, carrier out/in, ISP dead (demote + traffic through the
#   fallback), usage alert, re-installed pinned route evicted, ISP back
#   (promote), cable flap in an outage (resume demoted, never re-pin), daemon
#   restart in an outage (bare: resume demoted; with the route re-installed by
#   a deploy: short first window), HOLD (hotspot route gone), fallback route
#   lost while active.
#
# Failure marker for tests/negative/: "wifi-failover-vm:".
{pkgs}: let
  alertSink = pkgs.writeShellApplication {
    name = "wifi-failover-alert-sink";
    text = ''
      printf '%s|%s|%s\n' "$1" "$2" "$3" >> /run/wifi-failover-alerts.log
    '';
  };
in {
  name = "wifi-failover";

  nodes.machine = {
    lib,
    pkgs,
    ...
  }: {
    imports = [../modules/wifi-failover];

    # A host that filters strictly everywhere: the module must win on its
    # own two interfaces or neither probe ever sees a reply.
    boot.kernel.sysctl = {
      "net.ipv4.conf.all.rp_filter" = 1;
      "net.ipv4.conf.default.rp_filter" = 1;
      "net.ipv4.ping_group_range" = "1 0";
    };

    services.wifi-failover = {
      enable = true;
      ethernetInterface = "ethfail";
      fallbackInterface = "wlanfail";
      gateway = "10.99.0.1";
      pollIntervalSeconds = 1;
      reachabilityCheck = {
        enable = true;
        targets = [
          "203.0.113.10"
          "198.51.100.20"
        ];
        intervalSeconds = 1;
        failoverAfterSeconds = 3;
        failbackAfterSeconds = 3;
        probeTimeoutSeconds = 1;
      };
      fallbackUsageAlertBytes = 200000;
      alertCommand = "${alertSink}/bin/wifi-failover-alert-sink";
    };
    # Poll-level debug lines into the journal — the test asserts on them.
    systemd.services.wifi-failover.environment.DEBUG_POLL = "1";
    environment.systemPackages = [pkgs.iputils];
    system.stateVersion = lib.mkDefault "26.11";
  };

  testScript = ''
    import re
    import time

    UNIT = "wifi-failover.service"
    PINNED = "default via 10.99.0.1 dev ethfail"
    DEMOTED = "default via 10.99.0.1 dev ethfail metric 10000"
    STANDBY = "default via 10.99.1.1 dev wlanfail metric 100"
    DEMOTE = r"FAILOVER: uplink unreachable for \d+s \(carrier up\); demoting pinned default route"
    PROMOTE = r"RESTORE: uplink reachable again for \d+s"

    def journal():
        return machine.succeed(f"journalctl -u {UNIT} --no-pager -o cat")

    def seen(pattern):
        return len(re.findall(pattern, journal()))

    def wait_new(pattern, before, what, timeout=60):
        # The journal must hold MORE matches than `before`. Matching happens
        # here, not in a `journalctl | grep -q` pipeline: the driver's shell
        # runs under pipefail and grep -q's early exit SIGPIPEs a journal that
        # outgrows the pipe buffer.
        deadline = time.time() + timeout
        while seen(pattern) <= before:
            if time.time() > deadline:
                raise RuntimeError(
                    f"wifi-failover-vm: {what}: the daemon journal never showed another /{pattern}/. Last journal lines:\n"
                    + "\n".join(journal().splitlines()[-30:])
                )
            time.sleep(0.5)
        return seen(pattern)

    def wait_cmd(command, what, timeout=60):
        deadline = time.time() + timeout
        status, output = machine.execute(command)
        while status != 0:
            if time.time() > deadline:
                raise RuntimeError(
                    f"wifi-failover-vm: {what}: timed out waiting for `{command}` (last status {status}, output: {output.strip()})"
                )
            time.sleep(0.5)
            status, output = machine.execute(command)
        return output

    def first_default():
        return machine.succeed("ip -4 route show default | head -n 1").strip()

    # `ip route show` lines can end with a space (iproute2), so every exact
    # whole-line match runs over normalized lines.
    ROUTES = "ip -4 route show default | sed -E -e 's/[[:space:]]+$//' -e 's/[[:space:]]+/ /g'"

    def alerts():
        return machine.succeed("cat /run/wifi-failover-alerts.log")

    def wait_alert(pattern):
        wait_cmd(f"grep -qE -- '{pattern}' /run/wifi-failover-alerts.log", f"alert hook never received /{pattern}/")

    def isp_down():
        machine.succeed("ip netns exec isp ip addr del 203.0.113.10/32 dev lo")

    def isp_up():
        machine.succeed("ip netns exec isp ip addr add 203.0.113.10/32 dev lo")

    def wait_demoted(before, what):
        wait_new(DEMOTE, before, what)
        wait_cmd(
            f"{ROUTES} | head -n 1 | grep -qxF '{STANDBY}' && {ROUTES} | grep -qxF '{DEMOTED}'",
            f"{what}: the demoted primary must lose against the fallback (first default: " + first_default() + ")",
        )

    def wait_promoted(before, what):
        wait_new(PROMOTE, before, what)
        wait_cmd(f"! ip -4 route show default | grep -qF '{DEMOTED}'", f"{what}: the demoted copy must be gone")
        first = first_default()
        assert first == PINNED, f"wifi-failover-vm: {what}: the primary must be the best default again, got: {first}"

    # --- Leg 1: the unit tolerates the missing interface at boot, and the
    #     reachability check is on in the deployed unit ---
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit(UNIT)
    machine.succeed("systemctl is-active wifi-failover.service")
    assert "starting uplink reachability check (targets=203.0.113.10,198.51.100.20" in journal(), "wifi-failover-vm: the deployed unit must run the reachability check"

    # --- Wire the production topology (see the header) ---
    machine.succeed("ip netns add isp")
    machine.succeed("ip netns add cell")
    machine.succeed("ip link add ethfail type veth peer name ethpeer")
    machine.succeed("ip link add wlanfail type veth peer name wlanpeer")
    machine.succeed("ip link set ethpeer netns isp")
    machine.succeed("ip link set wlanpeer netns cell")
    machine.succeed("ip -n isp link set lo up")
    machine.succeed("ip -n isp addr add 203.0.113.10/32 dev lo")
    machine.succeed("ip -n isp addr add 10.99.0.1/24 dev ethpeer")
    machine.succeed("ip -n cell link set lo up")
    machine.succeed("ip -n cell addr add 198.51.100.20/32 dev lo")
    machine.succeed("ip -n cell addr add 10.99.1.1/24 dev wlanpeer")
    machine.succeed("ip addr add 10.99.0.2/24 dev ethfail")
    machine.succeed("ip addr add 10.99.1.2/24 dev wlanfail")
    machine.succeed("ip link set ethfail up")
    machine.succeed("ip link set wlanfail up")
    machine.succeed("ip -n cell link set wlanpeer up")
    # The qemu default (metric 0) must go: in production nothing else holds
    # metric 0, and the test driver's traffic rides the on-link 10.0.2.0/24
    # route, not the default.
    machine.succeed("ip route del default || true")
    machine.succeed(f"ip route add {PINNED}")
    machine.succeed(f"ip route add {STANDBY}")

    # --- Leg 2: the module's loose reverse-path filtering lands on both
    #     interfaces of a strict host, created here long after boot ---
    machine.succeed('test "$(cat /proc/sys/net/ipv4/conf/all/rp_filter)" = 1')
    wait_cmd(
        'test "$(cat /proc/sys/net/ipv4/conf/ethfail/rp_filter)" = 2 && test "$(cat /proc/sys/net/ipv4/conf/wlanfail/rp_filter)" = 2',
        "the module must set loose reverse-path filtering on both of its interfaces",
    )

    # --- Leg 3: cable in, then out and in again (the carrier trigger) ---
    machine.succeed("ip -n isp link set ethpeer up")
    wait_new(r"ethfail carrier UP", 0, "cable in")
    wait_new(r"uplink=up", 0, "cable in")
    assert first_default() == PINNED, f"wifi-failover-vm: cable in: the primary must be the best default, got: {first_default()}"

    machine.succeed("ip -n isp link set ethpeer down")
    wait_new(r"FAILOVER: carrier lost on ethfail", 0, "cable out")
    wait_cmd("! ip -4 route show default | grep -q 'dev ethfail'", "cable out: the pinned route must be gone")
    machine.succeed("ping -c1 -W2 198.51.100.20")

    machine.succeed("ip -n isp link set ethpeer up")
    wait_new(r"RESTORE: carrier back on ethfail", 0, "cable back")
    wait_cmd(f"{ROUTES} | grep -qxF '{PINNED}'", "cable back: the primary must be the best default again and match exactly once normalized")

    # --- Leg 4: ISP dead, cable in: demote, the fallback carries traffic ---
    with machine.nested("ISP dead with the cable in"):
        isp_down()
        wait_demoted(0, "ISP dead")
        # The hotspot's internet answers, the ISP's address does not (the
        # standby really carries the traffic), and the gateway itself still
        # answers: this failover came from the reachability check, not carrier.
        machine.succeed("ping -c1 -W2 198.51.100.20")
        machine.fail("ping -c1 -W2 203.0.113.10")
        machine.succeed("ping -c1 -W2 10.99.0.1")
        wait_alert(r"^failover\|")

        # --- Leg 5: fallback traffic is measured; an alert per 200000 bytes ---
        machine.succeed("ping -q -i 0.01 -c 150 -s 1400 -W 2 198.51.100.20")
        wait_new(r"FALLBACK USAGE: \d+ bytes through wlanfail after \d+s on fallback", 0, "usage marker")
        wait_alert(r"^usage\|")

        # --- Leg 6: a deploy re-installs the pinned route mid-outage ---
        machine.succeed(f"ip route add {PINNED}")
        wait_new(r"FAILOVER: pinned default route re-appeared while the uplink is unreachable", 0, "pinned route re-installed")
        wait_cmd(f"! {ROUTES} | grep -qxF '{PINNED}'", "the re-installed pinned route must be evicted")
        assert first_default() == STANDBY, f"wifi-failover-vm: after the eviction the standby must serve again, got: {first_default()}"

        # --- Leg 7: ISP back: promoted after the failback window ---
        isp_up()
        wait_promoted(0, "ISP back")
        machine.succeed("ping -c1 -W2 203.0.113.10")
        machine.fail("ping -c1 -W2 198.51.100.20")
        wait_new(r"FALLBACK USAGE: total \d+ bytes through wlanfail over \d+s on fallback", 0, "episode total")
        wait_alert(r"^restore\|")

    # --- Leg 8: a cable flap during an outage resumes demoted, never re-pins ---
    with machine.nested("cable flap during an outage"):
        demotes = seen(DEMOTE)
        isp_down()
        wait_demoted(demotes, "ISP dead again")
        restore_back = seen(r"RESTORE: carrier back")
        lost = seen(r"FAILOVER: carrier lost on ethfail")
        machine.succeed("ip -n isp link set ethpeer down")
        wait_new(r"FAILOVER: carrier lost on ethfail", lost, "cable out while demoted")
        wait_cmd("! ip -4 route show default | grep -q 'dev ethfail'", "cable out: every primary default must be gone, the demoted copy included")
        machine.succeed("ip -n isp link set ethpeer up")
        wait_new(
            r"FAILOVER: carrier back on ethfail but the uplink was unreachable before the cable went out; keeping the primary route demoted",
            0,
            "cable back in an outage",
        )
        assert seen(r"RESTORE: carrier back") == restore_back, "wifi-failover-vm: a cable flap during an outage must not re-pin the dead uplink"
        machine.succeed(f"ip -4 route show default | grep -qF '{DEMOTED}'")
        assert first_default() == STANDBY, f"wifi-failover-vm: cable back in an outage: the standby must still serve, got: {first_default()}"
        promotes = seen(PROMOTE)
        isp_up()
        wait_promoted(promotes, "ISP back after the flap")

    # --- Leg 9: a bare daemon restart during an outage resumes demoted ---
    with machine.nested("bare daemon restart during an outage"):
        demotes = seen(DEMOTE)
        isp_down()
        wait_demoted(demotes, "ISP dead for the restart")
        restore_back = seen(r"RESTORE: carrier back")
        failovers = len(re.findall(r"^failover\|", alerts(), re.MULTILINE))
        polls = seen(r"DEBUG poll=3 ")
        machine.succeed(f"systemctl stop {UNIT}")
        machine.succeed(f"systemctl start {UNIT}")
        wait_new(r"FAILOVER: demoted primary default route found at daemon start; keeping the uplink demoted", 0, "restart into the demotion")
        wait_new(r"DEBUG poll=3 ", polls, "a few rounds after the restart")
        assert seen(r"RESTORE: carrier back") == restore_back, "wifi-failover-vm: a daemon restart during an outage must not re-pin the dead uplink"
        assert first_default() == STANDBY, f"wifi-failover-vm: a restart into the demotion must keep the fallback first, got: {first_default()}"
        assert len(re.findall(r"^failover\|", alerts(), re.MULTILINE)) == failovers, "wifi-failover-vm: a restart into the demotion is no failover and must not announce one"

    # --- Leg 10: a deploy-style restart re-installs the pinned route: evicted ---
    with machine.nested("daemon restart with the pinned route re-installed"):
        # Stopped first, so the running daemon cannot evict the route before
        # the start.
        machine.succeed(f"systemctl stop {UNIT}")
        machine.succeed(f"ip route add {PINNED}")
        carrier_ups = seen(r"ethfail carrier UP")
        restore_back = seen(r"RESTORE: carrier back")
        demotes = seen(DEMOTE)
        machine.succeed(f"systemctl start {UNIT}")
        wait_new(r"ethfail carrier UP", carrier_ups, "restart")
        wait_demoted(demotes, "restart during an outage")
        assert seen(r"RESTORE: carrier back") == restore_back, "wifi-failover-vm: a daemon start during an outage must not re-pin the dead uplink"
        wait_cmd(f"! {ROUTES} | grep -qxF '{PINNED}'", "the re-installed pinned route must be evicted after the restart")
        promotes = seen(PROMOTE)
        isp_up()
        wait_promoted(promotes, "ISP back after the restart")

    # --- Leg 11: ISP dead and the hotspot route gone: HOLD, nothing moves ---
    with machine.nested("HOLD without a fallback"):
        machine.succeed(f"ip route del {STANDBY}")
        isp_down()
        wait_new(
            r"HOLD: uplink unreachable through ethfail for \d+s but fallback wlanfail is not usable \(no default route\); keeping the primary route",
            0,
            "HOLD",
        )
        assert first_default() == PINNED, f"wifi-failover-vm: HOLD must keep the primary route, got: {first_default()}"
        wait_cmd(f"! ip -4 route show default | grep -qF '{DEMOTED}'", "HOLD must not demote anything")
        wait_alert(r"^outage\|")
        isp_up()
        wait_alert(r"^outage-over\|")
        assert first_default() == PINNED, "wifi-failover-vm: nothing may change across an outage hold"
        machine.succeed(f"ip route add {STANDBY}")

    # --- Leg 12: the fallback route vanishes while it carries traffic ---
    with machine.nested("fallback route lost while active"):
        demotes = seen(DEMOTE)
        isp_down()
        wait_demoted(demotes, "ISP dead before the fallback is lost")
        machine.succeed(f"ip route del {STANDBY}")
        wait_new(
            r"FALLBACK USAGE: \d+ bytes through wlanfail over \d+s; fallback route gone, no usable default route left",
            0,
            "fallback lost",
        )
        wait_alert(r"^fallback-lost\|")
        machine.succeed(f"ip route add {STANDBY}")
        promotes = seen(PROMOTE)
        isp_up()
        wait_promoted(promotes, "ISP back after the fallback returned")

    # --- Leg 13: the daemon survived it all; every event reached the hook ---
    machine.succeed("systemctl is-active wifi-failover.service")
    hook_log = alerts()
    print("wifi-failover alert hook received:\n" + hook_log)
    for event in ["failover", "usage", "restore", "fallback-lost", "outage", "outage-over"]:
        assert re.search(rf"^{event}\|", hook_log, re.MULTILINE), f"wifi-failover-vm: the alert hook never received a {event} event"
  '';
}
