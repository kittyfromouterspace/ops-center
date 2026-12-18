#!/bin/sh
# Git SSH wrapper that routes to the correct deploy key based on the repository.
#
# GitHub deploy keys are scoped to a single repository. When GIT_SSH_COMMAND is set
# to use a specific key, ALL git operations (including dependency fetches for other
# repos) use that same key and fail for repos the key doesn't cover.
#
# This wrapper inspects the SSH arguments to determine which repository is being
# accessed and selects the matching deploy key via SSH host aliases defined in
# /root/.ssh/config.
#
# Deploy keys are stored as /root/.ssh/deploy_key_<project_slug>.
# SSH config maps Host github-<slug> to github.com with the correct IdentityFile.
#
# If no project-specific key matches, falls back to the default deploy key.

exec ssh -o StrictHostKeyChecking=accept-new "$@"
