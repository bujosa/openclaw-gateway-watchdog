# Incident postmortem — openclaw gateway port-exhaustion cascade (2026-05-21)

**Host:** priya (macOS, Darwin 25.3, arm64), openclaw v2026.4.14
**First user-visible failure:** 2026-05-21 17:07 EDT (Telegram cron alerts started failing)
**Detection:** 2026-05-24 21:00 EDT (3 days later — gateway still wedged)
**Resolution:** 2026-05-24 ~21:30 EDT (sysctl tuning + gateway kickstart, no reboot)
**Severity:** complete loss of openclaw functionality on the host; cron alerts to Telegram dead

## TL;DR

A transient network blip in the afternoon of 2026-05-21 made `api.telegram.org`
and a few other endpoints temporarily unreachable from priya. The openclaw
telegram channel reacted with multiple uncoordinated retry layers that, with
no exponential backoff and uncapped concurrency, **opened TCP sockets faster
than macOS could recycle them**. Once the ephemeral-port pool (16,384 ports,
30-second `TIME_WAIT`) was depleted, the kernel started returning
`EADDRNOTAVAIL` on every `connect()` — including connections the gateway
needed for its own internal localhost RPCs. The gateway stayed running and
its HTTP listener kept accepting, but every request silently hung because
its outbound calls (OpenAI, Telegram, internal pings) all failed with no
source port. The system never self-recovered because the same retry layers
kept generating new connection attempts as fast as old TIME_WAITs drained.

## Timeline (EDT)

| time              | event                                                                                  |
|-------------------|----------------------------------------------------------------------------------------|
| 2026-05-21 12:02  | `web_fetch` to `api.coingecko.com` fails (`getaddrinfo ENOTFOUND`) — DNS blip          |
| 2026-05-21 14:16  | telegram polling stalls: `getUpdates failed`; channel auto-restarts every 30 s         |
| 2026-05-21 15:17  | telegram channel activates `sticky IPv4-only dispatcher` (UND_ERR_SOCKET)              |
| 2026-05-21 16:17  | telegram channel switches to alternate Telegram API IP                                 |
| 2026-05-21 17:07:42 | first `EADDRNOTAVAIL` (to 149.154.167.220:443) — uncaught exception in openclaw      |
| 2026-05-21 17:00→18:00 | error rate explodes from 174/hr to 4 235/hr; cascade begins                       |
| 2026-05-21 18:02  | cron `priya-market-watch` emits the first user-visible failure to Telegram             |
| 2026-05-24 21:00  | user reports the cron is still failing; gateway is wedged                              |
| 2026-05-24 21:23  | manual `launchctl kickstart -k` of the gateway does not help                           |
| 2026-05-24 21:30  | `sysctl net.inet.ip.portrange.first=10000 net.inet.tcp.msl=1000` — gateway recovers   |
| 2026-05-24 21:45  | `ai.openclaw.watchdog` LaunchAgent installed to catch the next recurrence early       |

## Root cause

Three independent weaknesses lined up:

1. **No exponential backoff in openclaw's telegram channel.** Under a
   sustained outbound failure to `api.telegram.org`, three retry layers ran
   concurrently with fixed delays:
   - polling-runner restart every **30 s** after a stall
   - `fetch fallback` dispatcher swap on every `UND_ERR_SOCKET`
   - `native-approvals` connect-loop to `127.0.0.1:18789` every **~1 s**

   None of these had jitter, exponential backoff, or coordination, so they
   stacked instead of throttling.

2. **Uncapped retries in cron flows.** The four cron jobs on this host had
   `retries: null, timeout: null`. When the LLM call inside a flow began
   failing because of (1), the cron infrastructure retried as fast as it
   could, producing additional outbound HTTPS attempts.

3. **No port-exhaustion safeguard.** `EADDRNOTAVAIL` was surfaced as an
   `Uncaught exception` (`openclaw/dist/ssrf-D0WyJOyu.js:155`) and was
   immediately retried on the next event-loop tick. The error path generates
   *another* connection attempt, so the failure mode is self-amplifying.

Once the ephemeral pool (16,384 source ports, recycled at `2 × MSL = 30 s`)
was full, **every** outbound socket call across the host failed, including
ones the gateway needed to serve its own `/health` endpoint and ones the
telegram channel made to its own gateway over `127.0.0.1:18789`. From the
outside the gateway looked alive — `lsof -iTCP:18789` showed a `LISTEN`
socket — but every HTTP request hung at the first internal `fetch()`.

### Evidence

```
# top remote 4-tuples in TIME_WAIT during the incident
19975  to *:443
 2081  to 149.154.167.220:443    (api.telegram.org)
 1611  to 2606:4700::6810  :443  (Cloudflare)
 1422  to 2620:149:a16:f00 :443  (Apple)
 1092  to 160.79.104.10    :443  (Anthropic)
```

```
# OS reaction to a fresh connect()
$ curl https://api.openai.com/
curl: (7) Failed to connect to api.openai.com port 443 after 43 ms:
Couldn't connect to server
```

```
# meanwhile, the gateway looked healthy at the listener level
$ lsof -iTCP:18789 -nP
node 481 bujosa 15u IPv4 0xc927e13630e0fbc0 0t0 TCP *:18789 (LISTEN)
$ curl http://localhost:18789/health
curl: (28) Connection timed out after 5004 milliseconds
```

## Why a simple restart did not fix it

`launchctl kickstart -k ai.openclaw.gateway` and `launchctl bootout` both
brought the gateway down and back up, but the ~36 000 `TIME_WAIT` sockets
were system-wide state, not gateway state. As soon as the gateway came
back, the telegram channel re-armed its retry loops and the pool stayed
saturated. macOS also did not garbage-collect the historical zombie TWs on
its own — they persisted across multiple gateway restarts.

## Fix applied (no reboot)

1. Expand the ephemeral pool and shorten new-socket `TIME_WAIT`:
   ```bash
   sudo sysctl -w net.inet.ip.portrange.first=10000
   sudo sysctl -w net.inet.tcp.msl=1000
   ```
   This gave us 55 536 source ports — enough headroom that the 36 000
   stuck zombies no longer block new connections — and dropped recycle
   time for new sockets from ~30 s to ~2 s.

2. Persist the tuning at boot via a `LaunchDaemon`
   (`ai.openclaw.sysctl-tuning.plist`) — necessary because macOS does
   not honor `/etc/sysctl.conf`.

3. Kickstart the gateway. `/health` recovered to `200` in 2 ms and
   outbound HTTPS to OpenAI and Telegram started returning expected
   status codes immediately.

4. Install `ai.openclaw.watchdog` LaunchAgent to catch any recurrence in
   under two minutes (see [README](../README.md)).

## What we did *not* change

- The openclaw telegram channel's retry behaviour. The right fix lives
  upstream (exponential backoff, retry budgets, surface `EADDRNOTAVAIL`
  as a circuit-breaker signal instead of an uncaught exception). Until
  that lands, the watchdog catches the symptom.
- The cron `retries`/`timeout` settings. We left the schedules alone —
  the watchdog deals with the cascade before it gets that far.

## Lessons

- `KeepAlive=true` on a `LaunchAgent` is not the same as a liveness probe.
  It catches *crashes*, not *wedges*. Any long-running service that does
  outbound I/O needs an external `/health`-style watcher.
- Tight retry loops without exponential backoff are a port-exhaustion
  weapon waiting to fire.
- `net.inet.tcp.msl` only affects sockets created **after** the change;
  pre-existing zombie TIME_WAITs are not retroactively shortened.
- On macOS, `/etc/sysctl.conf` is silently ignored. Persist sysctl tuning
  via a `LaunchDaemon`.
