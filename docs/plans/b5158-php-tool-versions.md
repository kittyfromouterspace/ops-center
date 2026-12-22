# PHP version from `.tool-versions` (B-5158), core side

## Problem

PHP projects cannot pin PHP; the build agent and guests used Alpine's
`php84` only, and the reference Laravel shim starts `php-fpm84` by name.

## Change

The work is in opscenter-runtime 1.1.4 (`php` as an asdf-staged tool), the
build agent (pin picks `phpNN` for the build and the guest) and fusebox
(`php`/`php-fpm` links in the guest). Here:

- `shim-examples/laravel.sh` starts plain `php-fpm`, so it works for any
  pinned version.
- `docs/profiles.md`: how to pin PHP (`php 8.3` or `8.3.36` in
  `.tool-versions`; 8.2, 8.3 and 8.4 on Alpine 3.21/3.22; default 8.4;
  Alpine sets the patch level).

## Tests

- `laravel_shim_test.exs` asserts `php-fpm --nodaemonize` and no
  version-suffixed fpm.
