# wifi-failover

Standby failover from a static-IP ethernet interface to a NetworkManager WiFi
fallback, with two triggers: cable carrier (always on, fires within one poll)
and, opt-in, uplink reachability (a dead ISP with the cable still linked). See
the module header and `watch.sh` for the full problem/solution narrative
(kernel keeps static metric-0 defaults on carrier loss; the daemon evicts them
and re-adds on carrier return).

## Usage

```nix
{
  inputs.nixos-modules.url = "github:LarsArtmann/nixos-modules";
  # ... then:
  imports = [ nixos-modules.nixosModules.wifi-failover ];

  services.wifi-failover = {
    enable = true;
    ethernetInterface = "eno1";   # static, NixOS-managed primary
    fallbackInterface = "wlan0";  # NetworkManager hot standby
    gateway = "192.168.1.1";      # or leave null + set networking.defaultGateway
    pollIntervalSeconds = 1;
    trustFallbackInterface = true;
    # Opt-in: fail over on a dead ISP while the cable stays linked.
    # reachabilityCheck.enable = true;
    # fallbackUsageAlertBytes = 5 * 1024 * 1024 * 1024; # usage alert cadence
    # alertCommand = ./alert-hook;                      # <event> <summary> <body>
  };
}
```

## Options

| Option                   | Type         | Default   | Notes                                           |
| ------------------------ | ------------ | --------- | ----------------------------------------------- |
| `enable`                 | bool         | false     | inert until enabled                             |
| `ethernetInterface`      | str          | `"eno1"`  | primary (static IP)                             |
| `fallbackInterface`      | str          | `"wlan0"` | NM-managed standby                              |
| `gateway`                | nullOr str   | null      | null → derived from `networking.defaultGateway` |
| `pollIntervalSeconds`    | positive int | 1         | cable pull detected within one poll             |
| `trustFallbackInterface` | bool         | true      | adds fallback to `firewall.trustedInterfaces`   |
| `reachabilityCheck.enable` | bool        | false     | opt-in dead-ISP trigger (cable still linked)     |
| `reachabilityCheck.targets` | nonEmptyListOf str | `["1.1.1.1" "9.9.9.9"]` | anycast IPv4 targets; any answer = reachable |
| `reachabilityCheck.intervalSeconds` | positive int | 5 | seconds between reachability rounds            |
| `reachabilityCheck.failoverAfterSeconds` | positive int | 30 | silence needed before demotion; >= 2 rounds asserted |
| `reachabilityCheck.failbackAfterSeconds` | positive int | 120 | continuous answers before the promote         |
| `reachabilityCheck.probeTimeoutSeconds` | positive int | 2 | per-ping reply wait                            |
| `reachabilityCheck.demoteMetric` | positive int | 10000 | metric of the demoted primary route; >= 1000 asserted |
| `fallbackUsageAlertBytes` | nullOr positive int | null | usage alert cadence; measurement only, no cap |
| `alertCommand` | nullOr path | null      | `<cmd> <event> <summary> <body>` on fallback events |

## Design notes

- CARRIER is the first trigger and fires within one poll. UPLINK
  REACHABILITY is opt-in and slow on purpose: every target silent through the
  primary for `failoverAfterSeconds` (at least two rounds, asserted) AND the
  fallback proven working in the same round. The primary route is then demoted
  (not deleted) so device-bound probes keep testing it, and promoted after
  `failbackAfterSeconds` of continuous answers. This replaces the original
  "never ISP-probe-based" stance: the retired dual-wan probe failed over on
  2x 2s blips, and the difference is sustained evidence plus a verified
  fallback. STANDBY model, never ECMP: the fallback is typically a metered
  phone hotspot — no packet splitting. Fallback traffic is measured, never
  capped.
- Journal markers (pinned by tests): `FAILOVER: carrier lost`,
  `FAILOVER: uplink unreachable`, `RESTORE: carrier back`,
  `RESTORE: uplink reachable`, `HOLD:`, `FALLBACK ACTIVE:`,
  `FALLBACK USAGE:`.
- A daemon restart during an outage does not re-pin a dead uplink: one
  startup probe decides whether to start on the fallback.
- An eval-time assertion rejects enabling this together with a
  `services.dual-wan` option when one is declared.
- Fleet integrations (service registry entries, monitoring) are deliberately
  NOT in this module: an `options ? services.<registry>` guard cannot survive
  the enclosing `mkIf cfg.enable` with `enable = true` (the undeclared-option
  assignment materializes and fails the eval) — layer them at the delegation
  site where the registry option is always declared.
- `DEBUG_POLL=1` in the unit environment emits per-poll carrier/last-state
  journal lines for diagnosis.
