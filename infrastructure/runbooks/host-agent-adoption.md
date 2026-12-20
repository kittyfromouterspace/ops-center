# Hand the host agents to the reconciler

After bootstrap the host agent (`fusebox`) runs a release built natively on
each host, and its project is paused. Adoption makes the reconciler deploy the
host agent from the install's own builder, like every other project.

## Before you start

- The builder has built `fusebox` at the release tag: a `ready` build artifact
  exists (Platform → Fusebox → Builds).
- **The builder links against musl.** The hosts are glibc, so every host that
  runs the agent needs the musl runtime libraries in `/lib/x86_64-linux-musl`.
  The `musl` apt package provides only `libc.so`. Set
  `fusebox_release_libc: musl` in the inventory and run the `fusebox` role: it
  copies libstdc++, libgcc_s, ncursesw, OpenSSL, zlib and zstd from the build
  VM. Without them the new agent fails with
  `Error relocating …/beam.smp: … symbol not found`.
- Prove the release starts on each host, unprivileged and without touching the
  running agent:

  ```sh
  d=$(mktemp -d); chmod 755 $d
  tar xzf /var/lib/firecracker/artifacts/fusebox/<hash>.tar.gz -C $d
  cd /tmp && env -i PATH=/usr/bin:/bin HOME=/tmp RELEASE_DISTRIBUTION=none \
    RELEASE_COOKIE=smoke setpriv --reuid=nobody --regid=nogroup --clear-groups \
    $d/fusebox/bin/fusebox eval ':crypto.info_lib() |> IO.inspect()'
  rm -rf $d
  ```

  Host agents from 1.1.6 on run this check themselves before every swap and
  refuse a release that does not start.

## Adopt

```sh
/opt/app/bin/ops_center rpc 'OpsCenter.Release.Bootstrap.adopt_host_agent(servers: ["server1", "server2"], artifact_hash: "<sha256>")'
```

It sets the project's target servers, points the intent at the build and
unpauses it. The reconciler then deploys to every listed host: each extracts the
release next to the old one, keeps the old one as `/opt/fusebox-prev` and
restarts the unit. VMs run in their own units and keep running; the agent
re-adopts them on start.

## If an agent does not come back

Pause first, so the reconciler stops retrying:
`OpsCenter.Domain.ProjectIntent.pause(<fusebox project id>, authorize?: false)` (or Platform →
Fusebox → Pause). Then on the host:

```sh
mv /opt/fusebox /opt/fusebox-failed && mv /opt/fusebox-prev /opt/fusebox
systemctl restart fusebox
```
