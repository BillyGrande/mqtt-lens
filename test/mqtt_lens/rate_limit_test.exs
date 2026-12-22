defmodule MqttLens.RateLimitTest do
  @moduledoc """
  `MqttLens.RateLimit` (ml-afc.11, criterion 3).

  Specs: features/web-security.md ("Request limits": `/auth/*` 10 per minute,
  burst 5), architecture/supervision-tree.md ("Start order"),
  architecture/threat-model.md (T2).

  Contract for the implementer:

    * `lib/mqtt_lens/rate_limit.ex`: `use Hammer, backend: :ets,
      algorithm: :token_bucket` (hammer 7.6.1). It gives `hit/4` and
      `child_spec/1`. The ETS table has the name `MqttLens.RateLimit`.
    * `/auth/*` uses `hit(key, 1, 30, 6)`: 1 token per second, 30 tokens, 6
      tokens for each request. This is 5 requests at one time, then one
      request each 6 s (10 per minute). The key has the client IP, and the
      `/auth/*` routes share one bucket for each client IP.
    * `lib/mqtt_lens/application.ex`: `MqttLens.RateLimit` is a child of
      `MqttLens.Supervisor` with the id `MqttLens.RateLimit`. Its place is
      directly after `MqttLens.Auth.Flows`, thus before the `Auth.Oidc`
      children, the ingest supervisor and the endpoints.
    * The child has the option `:key_older_than` between 30 s and 10 min. The
      hammer default is 24 h: a client with many addresses then fills the
      memory for one day. A bucket is full again after 30 s, so a shorter time
      would give new tokens too early.

  The clock: hammer has no clock option. Its ETS row is
  `{key, tokens, time_of_last_refill_ms}`. `rewind/2` moves this time to the
  past. For the bucket, this is the same as time that passes. The tests do
  not sleep.
  """
  use ExUnit.Case, async: true

  alias MqttLens.RateLimit

  defp new_key, do: {:rate_limit_test, make_ref()}
  defp hit(key), do: RateLimit.hit(key, 1, 30, 6)

  defp rewind(key, ms) do
    assert [{^key, tokens, time}] = :ets.lookup(RateLimit, key)
    true = :ets.insert(RateLimit, {key, tokens, time - ms})
  end

  defp use_burst(key), do: for(_ <- 1..5, do: assert({:allow, _} = hit(key)))

  # In start order.
  defp children, do: MqttLens.Supervisor |> Supervisor.which_children() |> Enum.reverse()

  describe "hit/4 with the values of /auth/*" do
    test "allows 5 hits at one time and refuses the next hit" do
      key = new_key()
      use_burst(key)

      assert {:deny, wait_ms} = hit(key)
      assert wait_ms in 1..6_000
    end

    test "gives one hit back after 6 s, not before" do
      key = new_key()
      use_burst(key)

      rewind(key, 3_000)
      assert {:deny, _} = hit(key)

      rewind(key, 3_000)
      assert {:allow, _} = hit(key)
      assert {:deny, _} = hit(key)
    end

    test "allows 10 hits in the minute after the burst" do
      key = new_key()
      use_burst(key)

      for _ <- 1..10 do
        rewind(key, 6_000)
        assert {:allow, _} = hit(key)
        assert {:deny, _} = hit(key)
      end
    end

    test "a long idle time gives 5 hits, not more" do
      key = new_key()
      use_burst(key)

      rewind(key, :timer.hours(1))
      use_burst(key)
      assert {:deny, _} = hit(key)
    end

    test "each key has its own bucket" do
      key = new_key()
      use_burst(key)
      assert {:deny, _} = hit(key)
      assert {:allow, _} = hit(new_key())
    end
  end

  describe "the supervisor child" do
    test "is after Auth.Flows, and before the ingest supervisor and the endpoints" do
      wanted = [
        Phoenix.PubSub,
        MqttLens.Auth.Sessions,
        MqttLens.Auth.Flows,
        RateLimit,
        MqttLens.IngestSupervisor,
        MqttLensWeb.Endpoint,
        MqttLensWeb.OpsEndpoint
      ]

      ids =
        Enum.map(children(), fn
          {Phoenix.PubSub.Supervisor, _pid, _type, _modules} -> Phoenix.PubSub
          {id, _pid, _type, _modules} -> id
        end)

      assert Enum.filter(ids, &(&1 in wanted)) == wanted
    end

    test "deletes idle buckets in 30 s to 10 min" do
      assert {_id, pid, :worker, _modules} = List.keyfind(children(), RateLimit, 0)

      assert %{key_older_than: older_than, clean_period: period} = :sys.get_state(pid)
      assert older_than in 30_000..600_000
      assert period <= 600_000
    end
  end
end
