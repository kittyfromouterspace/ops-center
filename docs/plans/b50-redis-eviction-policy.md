# B-50: Redis maxmemory-policy becomes a role variable

The redis role hard-codes `maxmemory-policy volatile-lru`. Job queues on the
shared Redis (BullMQ, and the like) need `noeviction`: volatile-lru may evict
their TTL keys (locks, rate limits) under memory pressure, which loses or
repeats jobs silently. With noeviction, a full Redis refuses writes loudly
instead.

- `redis_maxmemory_policy` in the role defaults, default `volatile-lru`, so
  fleets that don't set it keep their behaviour. The template renders it.
- An installation whose Redis hosts queues sets `noeviction` in its
  inventory. A change to it restarts the Redis container (the existing
  redis.conf handler), so set it together with another rolling Redis change
  or in a maintenance window.
- Test: the template renders the variable and no literal policy is left;
  the default is volatile-lru.
- Follow-up (not here): alert when used_memory nears maxmemory.
