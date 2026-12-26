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

  # Waits for the fetches that run in the background. One left running would
  # ask for its stub in the next test, before that has one.
  defp await_fetches do
    _ = :sys.get_state(Realtime)

    for pid <- Task.Supervisor.children(Realtime.tasks()) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    end
  end

  test "a copy under a minute old is used as it is", %{feed: feed} do
    stub_delay(100)
    first = updates(feed)
    stub_delay(200)
    age!(feed, 45)

    assert updates(feed) == first
    await_fetches()
  end

  test "an older copy waits for the refresh", %{feed: feed} do
    stub_delay(100)
    first = updates(feed)
    stub_delay(200)
    age!(feed, 61)

    assert updates(feed) != first
  end

  test "finds a subway train by its trip id's tail, on or off its planned path" do
    live = ~w(000600_1..S03R 041100_Q..S16X008 142950_FS.N01R 099900_7..N24R)

    timetable =
      ~w(A-1_000600_1..S03R A-1_041100_Q..S16R A-1_142950_FS.N01R A-1_050000_Q..S16R)

    assert subway_trains(live, timetable) == %{
             "A-1_000600_1..S03R" => "000600_1..S03R",
             "A-1_041100_Q..S16R" => "041100_Q..S16X008",
             "A-1_142950_FS.N01R" => "142950_FS.N01R"
           }
  end

  test "a subway train never takes the live times of one that starts alike" do
    # The path's number tells the D trains apart. A live 5 train without one
    # yet could be either.
    live = ~w(044250_N..N72R 046850_D..N08X009 050000_5..N)

    timetable =
      ~w(A-1_044250_N..N72R A-1_044250_N..N33R A-1_046850_D..N07R A-1_046850_D..N08R) ++
        ~w(A-1_050000_5..N01R A-1_050000_5..N75R)

    assert subway_trains(live, timetable) == %{
             "A-1_044250_N..N72R" => "044250_N..N72R",
             "A-1_046850_D..N08R" => "046850_D..N08X009"
           }
  end

  # The live train each timetable trip is given.
  defp subway_trains(live, timetable) do
    stub_trips(live)
    subway = %Feed{id: System.unique_integer([:positive]), catalog_id: "mdb-516"}
    {:ok, updates, _at} = Realtime.updates(subway, timetable)
    Map.new(updates, fn {trip_id, [update]} -> {trip_id, update.trip_id} end)
  end

  test "an older copy is still used when the refresh fails", %{feed: feed} do
    stub_delay(100)
    first = updates(feed)
    Req.Test.stub(Transitmaps.Realtime, &Plug.Conn.send_resp(&1, 503, "down"))
    age!(feed, 61)

    assert updates(feed) == first
  end
end
