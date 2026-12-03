# Choir errorflow alert relay

The relay ships disabled. Before enabling it with a key, verify that the effective Tailscale SSH policy excludes `errorflow-alert` on choir, including group and wildcard rules. Record the check with `services.errorflow-alert.tailscaleSshAclChecked = true`.

Use tailnet TCP **2223** for the relay account. The dedicated `errorflow-alert-sshd.service` admits only the relay account and its key is restricted to the configured Mac tailnet addresses. Its cgroup allows 32 tasks and 128 MiB with no swap. The owner continues to use TCP **2222**. Keep 2223 out of public firewall rules.

## Owner activation

1. Restrict access to choir's TCP 2223 in the effective tailnet ACL to the Mac. Check broader grants for overlapping access. Any peer that can reach the port can occupy pre-authentication slots before the key's `from=` restriction applies.
2. On choir, check `ip -br address show dev tailscale0` for both a tailnet IPv4 address (`100.64.0.0/10`) and a tailnet IPv6 address (`fd7a:115c:a1e0::/48`). The listener needs both to start.
3. After the first switch, run `systemctl show errorflow-alert-sshd.service -p TasksMax -p MemoryMax` on choir. Expect `TasksMax=32` and `MemoryMax=134217728` (128 MiB). Run `ss -Hltn 'sport = :2223'` and confirm exactly four listeners on `127.0.0.1`, `::1`, and the two choir tailnet addresses.
4. From a non-tailnet host, verify that a TCP connection to choir on 2223 fails. From the Mac, offer only the relay key to `errorflow-alert` on 2222 with `IdentitiesOnly=yes` and the pinned host key for 2222. Confirm that SSH reaches authentication and returns `Permission denied (publickey)`.

Local processes can still occupy pre-authentication slots through the two loopback listeners used by the VM tests. The sender and overflow units' `After=time-sync.target` ordering waits for a synchronized clock only when `systemd-time-wait-sync.service` is enabled.

## Mac client before activation

Update the Mac client to use port 2223, pin the verified choir Ed25519 host key under `[<choir-tailnet-address>]:2223`, and set a hard timeout of **18 seconds per SSH attempt**. Choir's submitter keeps its **12-second socket deadline**, so the client needs time for SSH connection setup and authentication as well. The Mac client change is outside this repository.

Before activation, verify that persistent SSH exit `255` appears as a relay failure in the Mac digest. Stopping the firewall stops the relay listener. After starting the firewall again, run `sudo systemctl start errorflow-alert-sshd.service` on choir and verify the relay probe from the Mac.

The relay's `PerSourcePenalties max:30s` caps accumulated penalties from a source address. After a flood from the Mac's source address, new relay connections from that address can still fail before the SSH banner for about 30 seconds after the last penalty is recorded. Continued traffic that incurs penalties can renew the block. OpenSSH also retains its default 90-second penalty for a pre-authentication crash when creating a fresh penalty entry. Check for penalty messages with `sudo journalctl -b -u errorflow-alert-sshd.service --grep='[Pp]enalt'` if the Mac cannot reconnect.

`I-relay-probe tool relay:probe` checks local readiness without consuming quota or calling Telegram. Exit `75` defers the request before admission. Exit `4` means an attempt may have been reserved or delivered. Retry that outcome at most once using the same ID. An unconfirmed overflow summary is eligible for one retry after one hour, subject to both quota windows. Every attempt spends quota. After the retry, the next summary is eligible 24 hours after that retry's reservation.

## Telegram credential rotation

After the updated agenix credential is present on choir, restart `errorflow-alert-send.service`. Systemd loads a snapshot when the sender starts, so the existing sender continues to use the old token until restarted. The minutely overflow service loads its own snapshot each time it starts. Run the relay probe after the restart, then use a synthetic alert to verify receipt when testing the new token or chat.

```sh
sudo systemctl restart errorflow-alert-send.service
```

## Ledger recovery

The ledger is `/var/lib/errorflow-alert/relay.sqlite3`. The persistent `initialized` marker prevents silent reinitialization. On corruption the relay creates `recovery-required` and quarantines the database and any SQLite sidecar files in `corrupt-*` under the state directory. A missing database after initialization also blocks admission. To check the reason without exposing credential material, inspect the ledger and sender journals.

```sh
sudo journalctl -u errorflow-alert-ledger.service -u errorflow-alert-send.service
sudo systemctl stop errorflow-alert-overflow.timer
sudo systemctl stop errorflow-alert.socket errorflow-alert-send.service \
  errorflow-alert-overflow.service errorflow-alert-ledger.service
```

Preserve a copy of the stopped state directory, including markers, quarantine and sidecars, before modifying it. Keep the copy private to root. Restore a known-good SQLite backup when it covers the latest reservations and deduplication records. With the units stopped, move the current database and sidecars aside, install the verified backup as `relay.sqlite3` owned by `errorflow-send:errorflow-send` with mode `0600`, and keep `initialized` in place. If the backup includes SQLite sidecars, restore only the matching set. Remove `recovery-required` after installing the backup. A backup missing recent transactions can reopen spent quota and replay IDs. Keep delivery paused until the missing transactions are outside the 24-hour quota and deduplication windows, or use the fresh-start procedure.

The sender upgrades a v1 ledger to v2 in place. Keep the relay stopped if rolling back to the v1 sender, which would quarantine a v2 database. Preserve the v2 ledger for redeployment and follow the restore procedure if you need to resume on v1.

Use a fresh start only after the owner accepts losing the former deduplication history and any pending overflow count. Keep delivery stopped for at least 24 hours from the latest possible reservation before creating a new ledger. Archive the entire state directory, including `initialized`, `recovery-required` and any sidecars. The next ledger start creates a clean state directory and database. Review Mac IDs with unconfirmed outcomes before resuming delivery, since a fresh ledger cannot recognize an earlier send.

For either path, start the ledger first. Its start job also starts the socket. Confirm the ledger and socket are active and run the relay probe before restarting the overflow timer.

```sh
sudo systemctl start errorflow-alert-ledger.service
sudo systemctl is-active errorflow-alert-ledger.service errorflow-alert.socket
# Run the pinned relay probe from the Mac here.
sudo systemctl start errorflow-alert-overflow.timer
```
