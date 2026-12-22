# Next.js reference shim: migrate without npx, start the queue worker

The `:nextjs` guest is Alpine with `nodejs` and no npm, so the reference
shim's `npx prisma migrate deploy` cannot run. The builder (companion
ops-center-builder PR) now ships the Prisma schema, migrations and CLI.

- `migrate`: `node node_modules/prisma/build/index.js migrate deploy`; a no-op
  without `prisma/schema.prisma`.
- `daemon`: also start `dist/queue-worker.js` when the artifact has one.
- `stop`: stop both.
- `docs/profiles.md`: `NEXT_PUBLIC_*` comes from plain config at build time;
  the Prisma files and engine guard.

Test: `test/infrastructure/nextjs_shim_test.exs` runs the shim against a fake
app tree.
