defmodule Transitmaps.Realtime.CacheTest do
  # The cache is one process for the whole app, switched on here.
  use ExUnit.Case, async: false

  import Transitmaps.Realtime.GtfsRt, only: [encode: 1]

  alias Transitmaps.Gtfs.Feed
  alias Transitmaps.Realtime

  setup do
    Application.put_env(:transitmaps, :realtime_cache, true)
    on_exit(fn -> Application.put_env(:transitmaps, :realtime_cache, false) end)
    Req.Test.set_req_test_to_shared()
    %{feed: %Feed{id: System.unique_integer([:positive]), catalog_id: "mdb-9001"}}
  end

  defp stub_delay(delay) do
    update = [
      {1, encode([{1, "T1"}])},
      {2, encode([{1, 1}, {4, "ST1"}, {3, encode([{1, delay}])}])}
    ]

    body = encode([{1, encode([{1, "2.0"}])}, {2, encode([{1, "e"}, {3, encode(update)}])}])
    Req.Test.stub(Transitmaps.Realtime, &Plug.Conn.send_resp(&1, 200, body))
  end

  defp updates(feed) do
    {:ok, updates, _at} = Realtime.updates(feed, ["T1"])
    updates
  end

  # Makes the kept copy look `seconds` old.
  defp age!(feed, seconds) do
    at = System.monotonic_time(:millisecond) - seconds * 1000
    true = :ets.update_element(Transitmaps.Realtime.Feeds, feed.id, {3, at})
  end

  test "a copy under a minute old is used as it is", %{feed: feed} do
    stub_delay(100)
    first = updates(feed)
    stub_delay(200)
    age!(feed, 45)

    assert updates(feed) == first
  end

  test "an older copy waits for the refresh", %{feed: feed} do
    stub_delay(100)
    first = updates(feed)
    stub_delay(200)
    age!(feed, 61)

    assert updates(feed) != first
  end

  test "an older copy is still used when the refresh fails", %{feed: feed} do
    stub_delay(100)
    first = updates(feed)
    Req.Test.stub(Transitmaps.Realtime, &Plug.Conn.send_resp(&1, 503, "down"))
    age!(feed, 61)

    assert updates(feed) == first
  end
end
