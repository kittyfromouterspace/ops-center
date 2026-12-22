# Keys through the shared SshKey module (B-5143)

## Problem

A private key pasted into a single-line form field loses its line breaks;
a textarea sends CRLF. OpenSSH refuses both (`Load key ...: error in
libcrypto`). The build agent repairs such keys; OpsCenter does not, so a
deploy key that builds fine fails in the `latest` tag listing (B-5140), and
the stored secret stays broken.

## Change

`OpsCenter.Runtime.SshKey` (opscenter-runtime 1.1.3) is the one
implementation; OpsCenter uses it in three places:

1. `LatestTag.GitLsRemote` writes the deploy key with
   `SshKey.with_key_file/2` (repaired, 0600, private dir removed after).
2. `SshCertSigner` writes the CA key the same way (it was written first and
   chmodded after, and not repaired).
3. `Secret.set_secret`, the path every secret write takes (form, MCP,
   provisioning, bootstrap), stores a value that is a private key in its
   repaired form. Other values are stored as given.

## Tests

- `latest_tag_test`: the key handed to git is the repaired one.
- `secret_test`: a pasted (collapsed, CRLF) key is stored repaired; a
  non-key value is stored byte for byte.
- The signer's existing tests keep passing.
