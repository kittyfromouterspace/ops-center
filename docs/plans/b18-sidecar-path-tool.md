# B-18: set a project's sidecar disk over MCP

`sidecar_path` (the host block device attached to a project's VM as `/dev/vdb`)
has no MCP tool and no settings field; only the generic Project update writes it.
Giving a project a persistent disk therefore needs a raw update, which the MCP
surface forbids.

## Change

`set_project_resources` gains `sidecar_path`:
- a path under `/dev/zvol/` (a host zvol; no other device class), plain characters
  only;
- `none` clears it (the VM goes back to rootfs only);
- refused when another project, or a placement of another project, already names
  the same path: two VMs writing one ext4 device corrupt it;
- reported old -> new like the other fields. Changing it makes the project a
  recreate-swap project (`Reconciler.recreate_swap_project?/1`), so the next
  deploy stops the old VM before the new one starts.

The device must exist on the target host; fusebox's sidecar preflight reports a
missing or foreign device when the VM starts (unchanged).

## Tests first

`test/ops_center/domain/fleet_control_resources_test.exs`: set, clear, refuse a
path outside /dev/zvol, refuse odd characters, refuse a path another project or
placement holds, sidecar alone counts as "something to change".
