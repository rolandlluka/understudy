# Changelog

## Unreleased

- The new breaker option `:ignore` takes a function that returns `true` for failure reasons the breaker should not count, such as a missing API key that no retry can fix. The breaker neither counts those failures nor clears its count, and the fallback still gets the real reason instead of `:circuit_open`.

## 0.1.0 (2026-12-09)

The first release.

- `Understudy.run/2` runs a call in a supervised task with a deadline, checks its value with `:validate`, and falls back to the `:fallback` function when the call times out, crashes, returns an error or fails the check. The result says which one answered and why.
- Circuit breakers with the `:breaker` option: after failures in a row, calls skip the primary function for a while. `Understudy.Breaker.status/1` and `Understudy.Breaker.reset/1` read and reset them.
- Telemetry span events `[:understudy, :run, :start | :stop | :exception]`, with your own `:telemetry_metadata`.
- `Understudy.describe/1` turns a reason into a short phrase users can read.
