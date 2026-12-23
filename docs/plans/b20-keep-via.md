# set_binding keeps an existing binding's delivery when via is omitted (B-20 follow-up)

## Problem

B-20 (#101) makes `set_binding` update an existing binding in place. The tool's
`via` argument defaulted to `"bundle"` before the action ran, so re-pointing an
`env_file` binding to a new service or key without passing `via` also moved it
from the env file to the sealed bundle, without saying so. ValidateViaNotBootCritical
still blocks boot-critical variables, but an operator re-pointing a secret
would change how it is delivered without noticing.

## Change

- `via` has no default and may be omitted.
- A new binding with no `via` is `bundle`, as before.
- An existing binding with no `via` keeps its current delivery.
- An explicit `via` always applies. The reply names the delivery used.

## Tests first

`fleet_control_test.exs`:
- updating an `env_file` binding without `via` keeps `env_file`;
- an explicit `via` on update changes it.

The existing tests (default `bundle` on create, activating a staged binding,
re-pointing with an explicit `via`) are unchanged.
