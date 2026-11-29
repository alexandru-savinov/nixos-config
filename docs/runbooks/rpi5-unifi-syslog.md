# UniFi syslog on rpi5-full

The receiver accepts UDP syslog at `192.168.1.37:5514` from `192.168.1.1` on
`end0`. The host's iptables rules drop other traffic to that listener before
the filter table can accept a trusted interface. systemd owns the socket and
passes it to a standard-library Python worker running as `unifi-syslog`. The
worker starts at boot so it can report its heartbeat before any datagrams
arrive. It runs in a private network namespace and receives on the inherited
socket. Ubiquiti's external SIEM setup documents a server and port,
and its port reference lists UDP for syslog. Keep the gateway on UDP.
[UniFi System Logs & SIEM Integration](https://help.ui.com/hc/en-us/articles/33349041044119-UniFi-System-Logs-SIEM-Integration)
[Ubiquiti Required Ports Reference](https://help.ui.com/hc/en-us/articles/218506997-Required-Ports-Reference)

The SOC lead accepted the residual risk of unauthenticated UDP syslog. A host
already on the LAN can forge well-formed lines with the gateway's source
address. Those lines can count as traffic and can only raise or prolong
alarms. Recovery uses elapsed time and local collector health. The four
alarms are advisory and their notifications say “unauthenticated gateway
report.” Corroborate significant reports in the UniFi console. A flood can
also crowd out legitimate messages.

The four 48 MiB JSONL segments under `/var/lib/unifi-syslog/` retain up to
192 MiB of named event files. The receiver and root can read `events.jsonl`,
the rotated segments, `stats.json`, and `drops.json`. Firewall blocks count
toward valid traffic. Unknown events with a valid envelope are retained as raw lines.
Empty or malformed datagrams increment `rejected` without refreshing
`last_received`. Duplicate CEF security keys increment `ambiguous`. At each
tick the evaluator reads the socket's drop counter by inode from the host's
`/proc/net/udp`, including after a burst followed by silence. It records the
counter in `drops.json`. A counter change or a replacement socket starts a
20-minute hold from `last_drop`, the time of observation. Steady counters
allow the hold to expire. Event contents stay on rpi5. Use synthetic
fixtures in the repository and share only relevant summaries in `soc/FINDINGS`.

Vigil samples the feed every five minutes. A fresh heartbeat and a valid
line from the last 30 minutes give `unifi-feed` a `verde` verdict. No valid
lines or a stale feed gives `galben` for `unifi-feed` in the per-check dashboard.
Gatus accepts fresh advisory results, so the tiles can pass before the owner
enables export. A stopped collector, recent queue drops, and missing or expired
evaluator evidence have explicit failure diagnostics.
The evaluator publishes only fixed verdicts, reasons and opaque event IDs
for Vigil in `evidence.json`.

- IPS alerts at medium or above (CEF severity 4–10 or the equivalent text).
- Three failed admin logins within a rolling five-minute window across sources.
- Successful admin login from a known source outside `192.168.1.0/24` and
  `192.168.30.0/24`. The source comes from the login event. An absent or
  invalid source is recorded as unknown. Duplicate security fields in an
  admin login raise this alarm, and duplicates in an IPS event classify
  the event as high severity.
- Configuration changes.

Each alarm stays active for 20 minutes after its latest event. The first
notification follows Vigil's two-sample threshold. A later qualifying event
seen on a subsequent sample can send another notification on the same
incident. Recovery requires a fresh evaluator snapshot, a live receiver with
a heartbeat younger than 90 seconds, observable socket counters with no
active drop hold, and Vigil's 30-minute continuous healthy hold. The age of
the last datagram affects only `unifi-feed`. A quiet, healthy collector can
therefore close an incident 50 minutes after the last qualifying event,
rounded up to a Vigil tick.

## OWNER STEP

After the change is deployed, open **UniFi Network → Settings → Control
Plane / System → Activity Logging / SIEM Server** (or **Remote Syslog**).
Ubiquiti also documents the location as **Integration → System Logging /
SIEM**. Select **SIEM Server**, enter `192.168.1.37` and port `5514`,
and use UDP if the interface offers a transport selector. Enable the
available Security/Threats, Admin/System, Clients and Firewall categories.
[Ubiquiti setup instructions](https://help.ui.com/hc/en-us/articles/33349041044119-UniFi-System-Logs-SIEM-Integration)

## Closing check

1. **Before the owner step.** Verify that `unifi-syslog.socket` is active.
   After one Vigil tick, `unifi-feed` should be `galben` with reason
   `freshness-missing` when the receiver has seen no lines.

   ```sh
   systemctl is-active unifi-syslog.socket unifi-syslog.service
   sudo jq '.checks["unifi-feed"] | {verdict, reason}' /var/lib/vigil/dashboard.json
   ```

2. **Green, after the owner step.** On rpi5, verify that `lines` is positive and
   `sender` is `192.168.1.1`. After the next Vigil tick, the feed should show
   `verde`.

   ```sh
   sudo jq '{sender, lines, last_received, published_at, rejected, ambiguous, counts}' /var/lib/unifi-syslog/stats.json
   sudo jq '{rx_drops, last_drop}' /var/lib/unifi-syslog/drops.json
   sudo jq '.checks["unifi-feed"] | {verdict, reason}' /var/lib/vigil/dashboard.json
   ```

3. Note the current `.counts["admin-login"]` value. Log out of the UniFi console
   and back in. Within five minutes, confirm the counter increases and the
   active JSONL segment contains a new successful `admin-login` event. If a
   rotation intervened, check `events.1.jsonl` too. Review only the class,
   time and outcome in terminal output intended for sharing.

   ```sh
   sudo jq -c 'select(.class == "admin-login" and .outcome == "ok") |
     {received_at, class, outcome}' /var/lib/unifi-syslog/events.jsonl | tail -n 1
   ```

4. Verify that a synthetic line sent from another LAN host and, if routed to
   the LAN address, from a tailnet host is dropped. On rpi5, compare the
   packet counts on the two port 5514 DROP rules before and after each send.
   The matching DROP counter should rise. The probe should add nothing to
   the receiver's `lines` or `unknown` counters and leave no JSONL record.
   Legitimate gateway traffic can still update the counters during the check.

   ```sh
   # On rpi5
   sudo iptables -w -t mangle -vnxL INPUT | grep 'dpt:5514'
   sudo jq '{lines, unknown: (.counts.unknown // 0)}' /var/lib/unifi-syslog/stats.json

   # On the other LAN host or routed tailnet host
   printf '<134>Nov 29 12:00:00 fixture.example: Syslog closing probe\n' | nc -u -w 1 192.168.1.37 5514
   ```

5. After a cold boot and a firewall reload, repeat the socket-status and
   sender checks. Review the receiver and evaluator journals for startup,
   syscall or write errors.

6. Compare the captured wire shapes privately on rpi5 with the parser
   fixtures. Add synthetic fixtures that reproduce the same headers, IDs and
   fields with invented values, extend the matching test assertions, and run
   `python3 tests/test_unifi_syslog.py`. Keep captures and any fixtures that
   still contain LAN data private.
