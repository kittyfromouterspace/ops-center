# B-5175: the guest's nginx tells PHP the request is https

## Problem

HAProxy on every host terminates TLS and balances a project across its VMs
on all hosts. A request to a local VM arrives from the host's bridge
gateway, one to a VM on another host from the sending host's WireGuard
address. Laravel honours `X-Forwarded-Proto` only from trusted proxies, so
an app whose `TRUSTED_PROXIES` misses one of those addresses builds
`http://` URLs on some requests: the browser blocks the assets as mixed
content (seen on a Laravel/Filament app, every second request). Even a
complete list does not reach code that runs before the TrustProxies
middleware (service providers calling `asset()`). And the list is kept by
hand per project.

## Change

Every request that reaches a guest came in over https: the VM is reached
only through HAProxy, which terminates TLS. So the guest's nginx says so:

- `fastcgi_param HTTPS on;` after `include fastcgi_params`: PHP's
  `$_SERVER['HTTPS']` is on, Laravel's `isSecure()` is true without any
  trusted proxy, from the first line of the request.
- `set_real_ip_from` the installation's internal ranges (host bridges,
  default `172.20.0.0/16`; WireGuard between hosts, default
  `10.80.0.0/16`), `real_ip_header X-Forwarded-For`,
  `real_ip_recursive on`: `REMOTE_ADDR` is the client. Ranges, not host
  addresses: they do not change with deploys or added hosts.

With both, the app needs no `TRUSTED_PROXIES`.

- `shim-examples/laravel-nginx.conf`: a complete reference config with the
  above (listen on the project port, root /opt/app/public, fpm on
  127.0.0.1:9000, dotfiles denied).
- `laravel.sh` header points to it instead of describing nginx.conf.
- `docs/profiles.md`: why, and what to adjust when an inventory uses other
  ranges.

The earlier idea (EnvBuilder computing TRUSTED_PROXIES from the topology) is
dropped: the scheme fix would still miss pre-middleware code, and nginx has
the answer without any address.

## Tests

`test/infrastructure/laravel_shim_test.exs`: the reference config sets
`HTTPS on` after the fastcgi_params include, trusts X-Forwarded-For only
from the two ranges, and the shim header names the file. `nginx -t` is run
on it when nginx is installed on the test host (skipped otherwise).
