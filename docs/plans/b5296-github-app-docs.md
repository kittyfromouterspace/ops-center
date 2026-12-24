# B-5296: document the GitHub App and switch installations over

Epic B-5292. Phase 4 of 4. Builds on B-5293, B-5294 and B-5295.

## What

- `docs/github-app.md`: why the app (comparison with the OAuth token), the
  setup steps in Settings, the permissions and why each is needed, private key
  rotation, what `github_token_rejected` means in app mode, removing the app.
- `docs/web-interface.md`: the Settings entry and the webhook row.
- The release notes entry for `docs/upgrading.md` is written when the release
  is cut (the release session owns version sections); the text is in the PR.

## Owner steps per installation (not code)

1. Settings → GitHub → *Create GitHub App* (org owner), confirm on GitHub.
2. Install the app on the organisation; check Settings shows *Installed on*.
3. Watch for 24 h: no `github_token_rejected`, head poller and release channel
   run.
4. *Disconnect GitHub* to drop the personal OAuth token, and revoke it on
   GitHub.
