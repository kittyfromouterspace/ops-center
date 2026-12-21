# B-5130: MCP tool `set_project_resources`

## Problem

A project's VM resources (`cpu_units`, `memory_mb`, `disk_size_mb`) can only
be changed in the project settings form. The generic `update_project` MCP tool
is forbidden for good reasons (it accepts internal fields such as `vm_ip` and
`release_cookie`), so agents had no way to fix an undersized VM. Example: an
add-on created with the 512 MB default disk cannot assemble its image, and the
reconciler retries the start forever. `VmMemoryPressure` names the same gap.

## Change

A narrow admin-only `FleetControl` action, exposed on `/mcp`:

`set_project_resources(project, cpu_units?, memory_mb?, disk_size_mb?)`

- at least one value; each within bounds (cpu 1..32, memory 128..131072 MB,
  disk 512..262144 MB);
- disk is grow-only: fusebox never shrinks an image, so a lower value would do
  nothing; refused with that explanation;
- writes through `Project :update`, the same path as the settings form, so the
  intent/config-hash sync runs and the next VM start or swap uses the values;
- returns `old -> new` per changed field; an unchanged value is reported as
  such.

Agent policy: an admin control-plane write (`:write`, operator write, exposed),
paired with `get_project_by_slug` as its read-back in the tool-surface test.

## Tests

- `test/ops_center/domain/fleet_control_resources_test.exs`: each field changes;
  nothing given, out of bounds, disk shrink and an unknown project are refused;
  a non-admin is forbidden.
- Policy and tool-surface tests list the new tool.
