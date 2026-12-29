defmodule MqttLens.PublishLimitsTest do
  @moduledoc """
  The limits of `MqttLens.Publish` (ml-orl.7, criteria 1 and 2).

  Spec: features/publish.md, P5.2 to P5.4 and P5.6; threat-model.md, abuse cases 13 and 18. The
  contract is in `MqttLens.PublishChecksTest`. The clock of the limits stands still, so a bucket
  gets no token during a test.

  Not async: the parts of a send have registered names.
  """
  use ExUnit.Case, async: false

  import MqttLens.PublisherSetup, only: [publish_calls: 1, topic: 0]
  import MqttLens.PublishSetup

  alias MqttLens.Publish
  alias MqttLens.Publish.Limits

  @moduletag :capture_log

  # Runs all functions at the same time.
  defp together(funs) do
    tasks =
      for fun <- funs do
        Task.async(fn ->
          receive do
            :go -> fun.()
          end
        end)
      end

    for task <- tasks, do: send(task.pid, :go)
    tasks |> Task.await_many(15_000) |> Enum.frequencies()
  end

  test "many confirmations of one user at the same time: 10 sends, and the rest is refused" do
    start_world(publisher: [client_timeout: 2_000])
    # Two sessions of one user have one bucket.
    pages = [page(), page()]
    funs = for i <- 1..40, do: fn -> confirm(Enum.at(pages, rem(i, 2)), draft()) end

    assert together(funs) == %{:sent => 10, {:refused, :rate_limited} => 30}
    assert length(publish_calls(200)) == 10
  end

  test "many confirmations of many users at the same time: 10 sends of the full app" do
    start_world(publisher: [client_timeout: 2_000])
    pages = for i <- 1..6, do: page(sub: "user-#{i}")
    funs = for page <- pages, _ <- 1..8, do: fn -> confirm(page, draft()) end

    assert together(funs) == %{:sent => 10, {:refused, :rate_limited_total} => 38}
    assert length(publish_calls(200)) == 10
  end

  test "a prepare and a confirm are two events of one bucket" do
    start_world()
    page = page()

    for _ <- 1..5 do
      assert {:ok, draft} = Publish.prepare(page, topic(), "on")
      assert confirm(page, draft) == :sent
    end

    assert Publish.prepare(page, topic(), "on") == {:refused, :rate_limited}
    assert confirm(page, draft()) == {:refused, :rate_limited}
    assert length(publish_calls(100)) == 5
  end

  test "a refused event counts, and other users can send (abuse case 13)" do
    start_world()
    page = page()

    for _ <- 1..5 do
      assert Publish.confirm(page, "x", nil) == {:refused, :draft_missing}
      assert Publish.prepare(page, "", "on") == {:refused, :topic_invalid}
    end

    assert confirm(page, draft()) == {:refused, :rate_limited}
    assert publish_calls(100) == []
    assert confirm(page(sub: "user-2"), draft()) == :sent
  end

  test "P5.3: only a confirm that passes checks 1 to 7 uses the limit of the app" do
    start_world()

    for i <- 1..3 do
      page = page(sub: "reader-#{i}", publish_scope: nil)
      for _ <- 1..burst(), do: assert(confirm(page, draft()) == {:refused, :not_permitted})
    end

    page = page(sub: "user-2")
    for _ <- 1..burst(), do: assert(confirm(page, draft()) == :sent)
    assert Limits.take_total() == :limited
  end

  test "a bucket gets its tokens back, and the send works again" do
    world = start_world()
    empty_total()
    assert confirm(page(), draft()) == {:refused, :rate_limited_total}
    advance(world, 2_000)
    assert confirm(page(), draft()) == :sent
    assert confirm(page(), draft()) == {:refused, :rate_limited_total}
    assert [_one] = publish_calls(100)
  end
end
