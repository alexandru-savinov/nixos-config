# UniFi syslog on rpi5-full

The systemd socket binds UDP `192.168.1.37:5514`. The host's iptables rules
allow syslog only from `192.168.1.1` on `end0` and drop other traffic to the
listener before the filter table can accept a trusted interface. systemd
passes the socket to a Python worker running as `unifi-syslog` in a private
network namespace.

The socket refuses to start unless both `mangle INPUT` DROP rules are present.
Once installed, the rules stay in place through firewall reloads and stops,
so the listener fails closed even if a reload fails.

When removing the module, stop the socket and receiver on rpi5.

```sh
sudo systemctl stop unifi-syslog.socket unifi-syslog.service
```

After confirming both units are stopped, manually delete the rules.

```sh
sudo iptables -w -t mangle -D INPUT -p udp -d 192.168.1.37/32 --dport 5514 ! -i end0 -j DROP
sudo iptables -w -t mangle -D INPUT -p udp -d 192.168.1.37/32 --dport 5514 ! -s 192.168.1.1/32 -j DROP
```

UDP syslog is unauthenticated. A LAN host can forge well-formed lines with
the gateway's source address, and those lines can count as traffic. A flood
can crowd out legitimate messages. Corroborate significant reports in the
UniFi console.

Four 48 MiB JSONL segments under `/var/lib/unifi-syslog/` retain up to 192 MiB
of event data. The receiver and root can read the active `events.jsonl`, rotated
segments, `stats.json`, and `drops.json`. A valid syslog or UniFi CEF line is
stored in `raw` and counted under `counts.unknown` while event classification
is deferred. Empty and malformed datagrams increment `rejected` and leave
`lines` and `last_received` unchanged. `ambiguous` counts valid datagrams with
duplicate CEF extension fields. Each affected record also lists extra
occurrences by field in `duplicate_fields`.
UniFi SIEM forwarding sends RFC 3164 headers without a PRI, and the receiver
accepts only CEF bodies in that format.
The receiver processes up to 100 datagrams from the allowed sender per
monotonic clock second. Excess datagrams increment `rate_limited` before
parsing and leave no event record. The service runs with a 20% CPU quota,
nice level 10, and idle I/O scheduling.

The `unifi-syslog-drops` timer reads the kernel receive-drop count by socket
inode about once a minute, even after a burst followed by silence. Compare
`drops.json`'s `rx_socket` with `stats.json`'s `socket_inode` to confirm that
`rx_drops` refers to the current socket. `sampled_at` is the Unix timestamp of
the lookup. A missing inode row is reported as `rx_drops: null`. Captured
payloads stay on rpi5. Use synthetic lines in the repository and share only
relevant summaries in `soc/FINDINGS`.

## Owner step

After deployment, go to **Integration → System Logging / SIEM → SIEM Server**
in the UniFi Network console. Enter `192.168.1.37` and port
`5514`, and use UDP if the interface offers a transport selector. Enable the
available Security/Threats, Admin/System, Clients and Firewall categories.
[UniFi System Logs and SIEM Integration](https://help.ui.com/hc/en-us/articles/33349041044119-UniFi-System-Logs-SIEM-Integration)
[Ubiquiti Required Ports Reference](https://help.ui.com/hc/en-us/articles/218506997-Required-Ports-Reference)

## Closing check

1. On rpi5, verify that the socket, receiver and drop timer are active. Record
   the valid-line count before enabling export.

   ```sh
   systemctl is-active unifi-syslog.socket unifi-syslog.service unifi-syslog-drops.timer
   sudo jq '{sender, lines, last_received, rejected, ambiguous, rate_limited, counts, socket_inode}' /var/lib/unifi-syslog/stats.json
   ```

2. After the owner step, generate an ordinary console event such as signing
   out and back in. Rerun the stats command and confirm that `lines` increased,
   `sender` is `192.168.1.1`, and `last_received` is recent. Check the active
   segment for a new record, or `events.1.jsonl` if the log just rotated.
   The commands below display only receipt metadata and drop counters.

   ```sh
   sudo tail -n 1 /var/lib/unifi-syslog/events.jsonl | jq '{received_at, sender}'
   sudo jq '{rx_socket, rx_drops, sampled_at}' /var/lib/unifi-syslog/drops.json
   ```

3. From another LAN host, and from a tailnet host if it can route to the LAN
   address, send the synthetic probe below. Compare the port 5514 DROP rule
   counters on rpi5 before and after. The matching DROP counter should rise,
   and the probe should leave no JSONL record.

   ```sh
   # On rpi5
   sudo iptables -w -t mangle -vnxL INPUT | grep 'dpt:5514'

   # On the other LAN host or routed tailnet host
   printf '<134>Nov 29 12:00:00 fixture.example: Syslog closing probe\n' | nc -u -w 1 192.168.1.37 5514
   ```

4. After a cold boot and a firewall reload, repeat the socket-status and sender
   checks. Review the receiver and drop sampler journals for startup, syscall,
   or write errors.

## Next step

After the owner enables export in the console, design the alarm classes from
real lines captured on rpi5. Review the captures privately and make synthetic
fixtures with invented values for any observed headers and fields needed in
tests.
