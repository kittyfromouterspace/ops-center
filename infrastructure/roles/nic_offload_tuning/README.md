# nic_offload_tuning

Disables NIC segmentation/receive offloads on hosts whose NIC carries the
e1000e **"Detected Hardware Unit Hang"** erratum (B-691).

## Why

On 2026-07-22 `server7` fell off the network for ~32 minutes. The onboard
e1000e (`0000:00:1f.6`, I219 PCH) logged:

```
e1000e 0000:00:1f.6 eth0: Detected Hardware Unit Hang:
  TDH <9e>   TDT <88>
  next_to_use <88>   next_to_clean <9d>
  next_to_watch.status <0>
```

every 2 s from `22:25:12` until the reboot — 959 dumps. The TX descriptor ring
was wedged. Critically, **the host itself never crashed**: it kept writing to
the journal and pgbouncer kept serving local clients. Everything *off* the box
was dead — no WireGuard handshake, no ICMP, no SSH — so from the control plane
it looked like a dead host, while `zpool`/memory/CPU were all fine.

A prior episode (426 dumps, `Jul 21 22:31:52 -> 22:46:02`) self-recovered, which
is what established this as recurring rather than a one-off.

Disabling TSO/GSO stops the driver handing the NIC large super-frames to
segment in hardware — the path that wedges the ring.

## What it does

Installs `/usr/local/sbin/nic-offload-tuning.sh` plus a oneshot
`nic-offload-tuning.service` (enabled, `WantedBy=multi-user.target`).

`ethtool -K` settings are **not persistent** — they are lost on reboot, on a
link down/up, and on a driver reload. The unit, not a one-time command, is what
makes this durable (the B-666 reboot-durability lesson).

## Safety

The script reads `ethtool -i <iface>` and only acts when the driver is in
`nic_offload_target_drivers` (default: `e1000e`). On any other NIC it logs a
skip line and exits 0, so the play is safe to run across the whole fleet.

## Verify

```sh
systemctl status nic-offload-tuning.service
ethtool -k eth0 | grep -E '^(tcp-segmentation|generic-segmentation|generic-receive)-offload'
# expect: off  (on an e1000e host)

# Has the erratum fired since?
journalctl -k --no-pager | grep -c 'Detected Hardware Unit Hang'
```

## Run it

```sh
cd infrastructure
ansible-playbook playbooks/site.yml --tags nic-offload-tuning -l server7
```
