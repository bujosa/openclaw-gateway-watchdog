# openclaw-gateway-watchdog

A macOS LaunchAgent watchdog and a one-shot LaunchDaemon that together harden
the [openclaw](https://github.com/mariozechner/openclaw) gateway against the
ephemeral-port-exhaustion failure mode we observed on 2026-05-21 (see
[POSTMORTEM](docs/POSTMORTEM-2026-05-21.md)).

## What this does

1. **`ai.openclaw.sysctl-tuning`** — a `LaunchDaemon` that runs once at boot
   and applies two `sysctl` settings that make the macOS TCP stack much
   more tolerant of bursty outbound-HTTPS workloads:

   | sysctl                       | default | tuned  | effect                                                       |
   |------------------------------|---------|--------|--------------------------------------------------------------|
   | `net.inet.ip.portrange.first`| 49152   | 10000  | grows the ephemeral pool from 16,384 to 55,536 source ports  |
   | `net.inet.tcp.msl`           | 15000   | 1000   | drops new-connection `TIME_WAIT` from ~30 s to ~2 s          |

2. **`ai.openclaw.watchdog`** — a `LaunchAgent` that runs `watchdog.sh`
   every 60 seconds. It checks:
   - `GET http://localhost:18789/health` returns `200` within 5 s
   - `TIME_WAIT` socket count is below a critical threshold

   On two consecutive failures it `launchctl kickstart -k`s the gateway,
   subject to a 5-minute cool-down so it never restart-loops. Soft warnings
   (TIME_WAIT above a lower threshold but still safe) are logged but do not
   trigger a restart.

   Logs land in `~/.openclaw/logs/watchdog.log`.

## Install

```bash
git clone https://github.com/bujosa/openclaw-gateway-watchdog.git
cd openclaw-gateway-watchdog
./scripts/install.sh
```

The installer:
- copies `scripts/watchdog.sh` to `~/.openclaw/bin/watchdog.sh`
- copies `launchd/ai.openclaw.watchdog.plist` to `~/Library/LaunchAgents/`
- copies `launchd/ai.openclaw.sysctl-tuning.plist` to `/Library/LaunchDaemons/`
  (requires `sudo`)
- bootstraps both into launchd

Uninstall via `./scripts/install.sh --uninstall`.

## Why not just rely on `KeepAlive`?

The gateway's own `LaunchAgent` already has `KeepAlive=true`, but that only
fires if the gateway process exits. The failure mode that took priya down on
2026-05-21 did not crash the process: the HTTP listener stayed bound and
`accept`ed connections, but every outbound `fetch()` from inside the gateway
returned `EADDRNOTAVAIL` because the kernel could not allocate a source port.
`KeepAlive` is blind to that. This watchdog watches a black-box signal
(`/health`) so it catches the wedged-but-running case.

## Tunables

Edit `scripts/watchdog.sh`:

| variable               | default | meaning                                                |
|------------------------|---------|--------------------------------------------------------|
| `HEALTH_TIMEOUT_S`     | 5       | per-probe HTTP timeout                                 |
| `TIME_WAIT_WARN`       | 20000   | log a warning above this count                         |
| `TIME_WAIT_CRIT`       | 45000   | treat as degraded above this count (~80% of pool)      |
| `CONSECUTIVE_FAILS`    | 2       | failures required before recovery action               |
| `COOLDOWN_S`           | 300     | minimum seconds between two recovery actions           |
| `EXTERNAL_PROBE_HOST`  | api.telegram.org | host curl-probed before deciding to restart   |

## Status / scope

Built and validated against `openclaw` v2026.4.14 on macOS 25.3 (Darwin
arm64). The watchdog itself has no openclaw-specific dependencies beyond
the `/health` endpoint shape and the gateway's launchd label
(`ai.openclaw.gateway`).
