# Release signing

Release tags are signed with an SSH key used only for this, starting with
v1.1.1. Earlier tags are unsigned. The trusted public keys are in
`release-signers` at the root of this repository; ops-center-host and
ops-center-builder releases use the same keys.

Release key fingerprint (Ed25519):
`SHA256:jf/GX+jnEP7ViBynuLoHkoRbF2UF7bNNM5Veq49YcTg`

## Verify a tag

```sh
git -c gpg.ssh.allowedSignersFile=/path/to/release-signers verify-tag v1.1.1
```

Keep your own copy of `release-signers`, outside the checkout you verify, and
compare the fingerprint when you first copy it. Someone who can change the
repository could also change the file in it.

## Following releases automatically

An installation can watch for new signed tags and build them itself: see
`infrastructure/runbooks/release-channel.md`. Nothing is shipped: the
installation's own builder fetches the tag, checks it with `git verify-tag`
against the installation's copy of `release-signers`, and builds it.

A tag message line `Migrations: breaking` marks a release whose migrations an
older release cannot run against. The channel then always asks for approval,
even in `auto` mode.

## Sign a release

Bump the version in `mix.exs` of ops-center-host and ops-center-builder
(`@version`) and merge that first: their releases report this version, and the
host-agent status compares it with the pinned tag. ops-center derives its
version from the commit date. Run the quality gate on the commit, then:

```sh
git -c gpg.format=ssh -c user.signingkey=~/.ssh/ops-center-release \
  tag -s v1.1.2 -m "OpsCenter 1.1.2" <commit>
```

Never move a published tag. Fix a bad release with a new version.

## Change the key

Add the new key to `release-signers` in a release signed with the old key. If
the old key has leaked, remove it and announce the new fingerprint outside this
repository.
