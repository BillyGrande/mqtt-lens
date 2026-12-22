defmodule MqttLens.RateLimit do
  @moduledoc """
  The rate limit counters: token buckets in an ETS table that this process owns
  (features/web-security.md, "Request limits"; threat model T2).

  `hit(key, refill_per_second, capacity, cost)` returns `{:allow, tokens}` or
  `{:deny, wait_ms}`. When the process does not run, `hit/4` raises, so the
  caller fails closed.
  """
  use Hammer, backend: :ets, algorithm: :token_bucket
end
