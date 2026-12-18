# Log shipping silent (LogShippingSilent, B-1740)

A source that shipped at least 100 lines to its host's VictoriaLogs in the last
24 h sent **none** in the last 30 min. VictoriaLogs is the fleet's single log
store and `get_logs` / `list_log_sources` (ops_center MCP) the single way agents
read logs, so this is a diagnosis outage even when nothing else is wrong.

## Read first

- `list_log_sources` — per host, which projects (`apps`) and host units
  (`host_units`) logged in the window. Compare `since: "30m"` with `since: "24h"`.
- `get_logs(server: "serverN")` — anything at all arriving from that host?

## Host syslog silent (`scope_key: serverN/syslog`)

Everything a host logs goes journald → rsyslog → `omfwd` TCP →
VictoriaLogs `{{wireguard_ip}}:5140` (`/etc/rsyslog.d/50-victorialogs.conf`,
role `victorialogs`).

1. `systemctl status rsyslog` — running? Recent errors?
2. `ss -tnp | grep 5140` — is the forward connection established?
3. The forward queue spills to disk under `/var/spool/rsyslog` (`fwd_victorialogs*`)
   when VictoriaLogs is unreachable; a growing spool means VL is not accepting.
4. `ss -ltn 'sport = :5140'` — VictoriaLogs' syslog listener up? If not, see
   `victoria-logs-down.md`.
5. Re-apply: `ansible-playbook playbooks/site.yml -l serverN --tags victorialogs`.

## App silent (`scope_key: serverN/<slug>`)

The app ships structured logs itself (its VictoriaLogs shipper, `VICTORIALOGS_URL`
= the host's fc-bridge `:9428`). Its replica is live, so the app is running but
not shipping.

1. `get_env(project)` — `VICTORIALOGS_URL` set and pointing at this host's bridge?
2. App-side shipper errors usually appear in the guest console, which still
   reaches the host journal: `get_logs(server: "serverN", unit: "firecracker",
   filter: "_msg:~\"VictoriaLogs\"")`.
3. A recycle (`recycle_vm`) re-renders the env and restarts the shipper.

## Not this rule

- VictoriaLogs itself down → `VictoriaLogsDown`.
- A host gone entirely → `HostSilent`.
