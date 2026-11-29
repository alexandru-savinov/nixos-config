# UniFi syslog on rpi5-full

The receiver accepts UDP syslog at `192.168.1.37:5514` from `192.168.1.1` on
`end0`. The host's iptables rules drop other traffic to that listener before
the filter table can accept a trusted interface. systemd owns the socket and
passes it to a standard-library Python worker running as `unifi-syslog`. This
uses one parser process for reception, classification and rotation on the 4 GB
Pi. The worker runs in a private network namespace and can only receive on the
inherited socket. The Ubiquiti instructions specify a server and port. Use UDP
for this deployment. [UniFi System Logs & SIEM Integration](https://help.ui.com/hc/en-us/articles/33349041044119-UniFi-System-Logs-SIEM-Integration)

Files under `/var/lib/unifi-syslog/` are readable by the receiver and root.
The four 48 MiB JSONL segments retain at most 192 MiB of events. The active
segment is `events.jsonl`. Rotation discards the oldest segment. The small
`stats.json` snapshot counts accepted messages by class, including firewall
blocks, and records the sender and receipt time. Unknown messages are
retained as raw lines in JSONL. Event contents stay on rpi5. Use only synthetic
fixtures in the public repository, and share only relevant summaries in
`soc/FINDINGS`.

Vigil samples the feed every five minutes. `unifi-feed` is `verde` when the
last accepted line is younger than 30 minutes and `galben` when it is stale
or no lines have arrived. The SOC alarm stamp checks use the existing Vigil
incident delivery for these events.

- IPS alerts at medium or above (CEF severity 4–10 or the equivalent text).
- Three failed admin logins within a rolling five-minute window across sources.
- Successful admin login from a known source outside `192.168.1.0/24` and
  `192.168.30.0/24`. The source comes from the login event. An absent or
  invalid source is recorded as unknown.
- Configuration changes.

Each alarm stays active for 20 minutes after the latest qualifying event so
the existing two-sample Vigil threshold can observe it.

## OWNER STEP

After the change is deployed, open **UniFi Network → Settings → Control
Plane / System → Activity Logging / SIEM Server** (or **Remote Syslog**).
Ubiquiti also documents the location as **Integration → System Logging /
SIEM**. Select **SIEM Server**, enter `192.168.1.37` and port `5514`,
and use UDP if the interface offers a transport selector. Enable the
available Security/Threats, Admin/System, Clients and Firewall categories.
[Ubiquiti setup instructions](https://help.ui.com/hc/en-us/articles/33349041044119-UniFi-System-Logs-SIEM-Integration)

## Closing check

1. **Red, before the owner step.** Verify that `unifi-syslog.socket` is active.
   After one Vigil tick, `unifi-feed` should be `galben` with reason
   `freshness-missing` when the receiver has seen no lines.

   ```sh
   systemctl is-active unifi-syslog.socket
   sudo jq '.checks["unifi-feed"] | {verdict, reason}' /var/lib/vigil/dashboard.json
   ```

2. **Green, after the owner step.** On rpi5, verify that `lines` is positive and
   `sender` is `192.168.1.1`. After the next Vigil tick, the feed should show
   `verde`.

   ```sh
   sudo jq '{sender, lines, last_received, counts}' /var/lib/unifi-syslog/stats.json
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
   printf 'unifi-syslog-closing-probe\n' | nc -u -w 1 192.168.1.37 5514
   ```

5. Compare the captured wire shapes privately on rpi5 with the parser
   fixtures. Add synthetic fixtures that reproduce the same headers, IDs and
   fields with invented values, extend the matching test assertions, and run
   `python3 tests/test_unifi_syslog.py`. Keep captures and any fixtures that
   still contain LAN data private.
