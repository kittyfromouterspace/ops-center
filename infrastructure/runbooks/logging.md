# Logging on the fleet (B-1740)

**VictoriaLogs is the one log store. `get_logs` (ops-center MCP) is the one way to read it.**
Do not SSH in for `journalctl` / `tail` to investigate — everything below lands in VictoriaLogs.

## What lands where

| Source | Path | Stored as |
|---|---|---|
| Host units (systemd, patroni, pgbouncer, fusebox, sshd, kernel, …) | journald → rsyslog (`ForwardToSyslog=yes`) → `omfwd` TCP → the host's VictoriaLogs syslog listener (`wireguard_ip:5140`) | `app_name` = program, `hostname` = host |
| HAProxy request + state lines | `log tcp@wireguard_ip:5140` straight from HAProxy | `app_name: haproxy` |
| VM app logs (Elixir apps, fusebox) | the app's own VictoriaLogs shipper → the host's `fc_bridge_ip:9428` | `service` = project slug, `host` = BEAM node |
| VM syslog (non-BEAM guests) | UDP 514 on the host bridge → rsyslog → VictoriaLogs | `app_name`, `hostname` |
| server3 (no local VictoriaLogs) | rsyslog forwards to a peer's VictoriaLogs | `hostname: server3` |

Each fleet host with a fc-bridge runs its own VictoriaLogs (`http://172.20.N.1:9428`,
30 days / 10 GB); `get_logs` fans out over all of them.

## Reading logs (agents and humans)

- `list_log_sources(since: "1h")` — per host, which projects and host units are logging.
- `get_logs(project: "coding_agent", filter: "level:error", since: "6h")` — one project's app logs.
- `get_logs(server: "server4", unit: "patroni")` — one host program.
- `get_logs(server: "server7", since: "30m")` — everything from one host.
- `get_logs(filter: "_msg:~\"timeout\"", since: "24h")` — fleet-wide grep.

## Deliberately NOT logged

- Guest-console echoes of `GET /health` / `Sent 200 in …` (rsyslog `10-drop-noise.conf`).
- fusebox's read-only `systemctl is-active` / `show MainPID` sudo polls (sudoers `FUSEBOX_POLL`).
- HAProxy heartbeat / telemetry / host_facts / health requests that **succeed** (logged when they fail).

## The local journal

Bounded (`journald.conf.d/50-fleet.conf`: 2 G, 30 days) and kept readable by
`/usr/local/sbin/fix-journal-underlay` (role `victorialogs`): with `/var/log` a separate ZFS
dataset, journald used to write into a `/var/log/journal` hidden under the mount. Re-apply with
`ansible-playbook playbooks/site.yml -l serverN --tags victorialogs`.

## When a source goes quiet

`LogShippingSilent` fires — see `log-shipping-silent.md`. VictoriaLogs itself down → `victoria-logs-down.md`.
