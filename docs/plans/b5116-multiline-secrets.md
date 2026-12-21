# B-5116: multi-line secrets keep their line breaks

## Problem

The secrets form's value field was `<input type="password">`. Browsers strip
CR/LF from single-line inputs, so a pasted SSH deploy key or TLS key was
stored as one line and OpenSSH refused it (`error in libcrypto`). There is no
other way to enter a multi-line value: no REST value API, and the MCP tool
takes no values on purpose.

## Change

- The value field becomes a masked textarea (no spellcheck, autocomplete or
  autocapitalisation).
- `OpsCenter.SecretValue.normalize/1` runs before saving: a PEM block gets LF
  line endings (a textarea sends CRLF); a PEM whose body has no line breaks is
  refused with a clear message; every other value is passed on unchanged.
- Repairing keys already stored is the build agent's part
  (ops-center-builder, same ticket).

## Tests

- `test/ops_center/secret_value_test.exs`: CRLF to LF, collapsed PEM refused,
  ordinary values untouched.
- `test/ops_center_web/live/secrets_multiline_test.exs`: the field is a
  textarea; a CRLF key is stored with LF; a collapsed key is refused and not
  stored.
- Keys are generated from random bytes (`test/support/fake_pem.ex`); no key
  material is in the repo.
