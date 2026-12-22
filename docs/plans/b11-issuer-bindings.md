# The bundle migration leaves the control plane's own bindings alone

## Problem
`Release.migrate/0` runs `migrate_bindings_to_bundle/0` on every release
start. It flips every active `:env_file` binding with a sensitive-looking name
to `via: :bundle`, for every project. On the control plane (`ops_center`) that
is wrong and noisy:

- `ops_center` is the issuer of sealed bundles and fetches none.
  `EnvBuilder.issuer_bindings/3` merges its `:bundle` bindings back into the
  env file, and `Release.Bootstrap.prepare_control_plane/1` and
  `VictoriaLogs.SelectPassword` create them `via: :env_file` on purpose. The
  flip changes nothing it should.
- In `bin/migrate` the update is rolled back for each of the eight
  control-plane secrets, and every release logs eight multi-line
  `ERR [ops_center] ... transaction rolling back` errors. Real migration
  errors drown in them.

The same candidate rule is copied in `mix opscenter.migrate_bindings_to_bundle`.

## Change
1. `OpsCenter.ControlPlane.BundleMigration` (pure): `candidate?/1` and
   `candidates/1`, the one rule both callers use: active, `:env_file`,
   sensitive name, not boot-critical, and **not a binding of the issuer
   (`ops_center`)**.
2. `Release.migrate_bindings_to_bundle/0` and the mix task use it.
3. A failed flip is reported in one line (the exception message, not the
   whole Ash error struct).

No migration. Bindings already flipped on any installation stay as they are
(`issuer_bindings/3` keeps delivering them).

## Tests
- `candidate?/1`: a sensitive `:env_file` binding of a project is a
  candidate; the same binding on `ops_center` is not; boot-critical names,
  inactive bindings, `:bundle` bindings and non-sensitive names are not.
- `Release.migrate_bindings_to_bundle/0` against the test DB: a project's
  sensitive binding is flipped, the control plane's is left `:env_file`, and
  nothing is logged as an error.
