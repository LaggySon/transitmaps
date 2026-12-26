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

  defp stub_delay(delay), do: stub_trips(["T1"], delay)

  defp stub_trips(trip_ids, delay \\ 60) do
    entities =
      for trip_id <- trip_ids do
        update = [
          {1, encode([{1, trip_id}])},
          {2, encode([{1, 1}, {4, "ST1"}, {3, encode([{1, delay}])}])}
        ]

        {2, encode([{1, trip_id}, {3, encode(update)}])}
      end

    body = encode([{1, encode([{1, "2.0"}])} | entities])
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

  test "finds a subway train by the tail of its trip id, whatever its path" do
    subway = %Feed{id: System.unique_integer([:positive]), catalog_id: "mdb-516"}
    stub_trips(~w(000600_1..S03R 041100_Q..S16X008 040500_Q..S 099900_7..N))

    whole = "AFA25GEN-1092-Weekday-00_000600_1..S03R"
    other_path = "BFA26GEN-Q022-Saturday-00_041100_Q..S16R"
    no_path = "BFA26GEN-Q022-Saturday-00_040500_Q..S16R"
    unknown = "BFA26GEN-Q022-Saturday-00_050000_Q..S16R"

    {:ok, updates, _at} = Realtime.updates(subway, [whole, other_path, no_path, unknown])

    assert Map.new(updates, fn {id, [update]} -> {id, update.trip_id} end) == %{
             whole => "000600_1..S03R",
             other_path => "041100_Q..S16X008",
             no_path => "040500_Q..S"
           }
  end

  test "an older copy is still used when the refresh fails", %{feed: feed} do
    stub_delay(100)
    first = updates(feed)
    Req.Test.stub(Transitmaps.Realtime, &Plug.Conn.send_resp(&1, 503, "down"))
    age!(feed, 61)

    assert updates(feed) == first
  end
end
