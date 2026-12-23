# B-5199: the metrics throttle test cannot straddle a limiter window

`MetricsIngestControllerTest` "more than 3 pushes per grant per minute are
throttled" pushes 4 times and expects 429 on the 4th. `OpsCenter.RateLimiter`
(Hammer `:ets`, `:fix_window`) counts per window `div(now_ms, 60_000)`, aligned
to the clock. Pushes that straddle a minute boundary land in two windows, so
the 4th gets 202. This failed two release gates on 2026-12-23.

## Fix (test only)

- `ms_left_in_window(now_ms, scale)`: the time left in the current window.
- Before the pushes, if less than 5 s is left, sleep into the next window.
  This adds at most 5 s, and only about 1 run in 12.
- The controller and the limiter are unchanged.

## Tests first

`ms_left_in_window/2` at the edges: 0 ms into a window, 1 ms before its end,
and an arbitrary point. The throttle test then uses the wait.
