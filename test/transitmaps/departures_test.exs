defmodule Transitmaps.DeparturesTest do
  use Transitmaps.DataCase, async: true

  import Transitmaps.Realtime.GtfsRt, only: [encode: 1]

  alias Transitmaps.{Departures, Gtfs, GtfsFixture, Repo}
  alias Transitmaps.Gtfs.{Feed, Importer, Stop}

  @moduletag :tmp_dir

  # Monday 2 March 2026, half past seven in London (GMT, so UTC too).
  @today ~D[2026-03-02]
  @now ~U[2026-03-02 07:30:00Z] |> DateTime.to_unix()

  @every_day {"calendar.txt",
              "service_id,monday,tuesday,wednesday,thursday,friday,saturday,sunday,start_date,end_date\n" <>
                "S1,1,1,1,1,1,1,1,20260101,20261231\n"}

  # One agency's feed of one daily train from "Station 1" to `destination`,
  # returning the id of the stop it leaves from.
  defp listing!(dir, name, agency, destination, opts \\ []) do
    time = Keyword.get(opts, :time, "08:01:00")
    arrival = Keyword.get(opts, :arrival, "09:10:00")

    files = [
      {"routes.txt",
       "route_id,agency_id,route_short_name,route_long_name,route_type\n" <>
         "R1,A1,#{name},Tiny Line,#{Keyword.get(opts, :type, 2)}\n"},
      {"trips.txt",
       "route_id,service_id,trip_id,direction_id,shape_id,trip_headsign\n" <>
         "R1,S1,T1,0,SH1,#{destination}\n"},
      {"stops.txt",
       "stop_id,stop_name,stop_lat,stop_lon,location_type,parent_station,platform_code\n" <>
         "P1,Station 1,51.50,-0.20,1,,\n" <>
         "ST1,Station 1,51.50,-0.20,0,P1,#{opts[:platform]}\n" <>
         "ST2,Station 2,51.52,-0.10,0,,\n" <>
         "ST3,Station 3,51.54,0.00,0,,\n"},
      {"stop_times.txt",
       "trip_id,arrival_time,departure_time,stop_id,stop_sequence\n" <>
         "T1,#{time},#{time},ST1,1\n" <>
         "T1,09:00:00,09:00:00,ST2,2\n" <>
         "T1,#{arrival},#{arrival},ST3,3\n"}
    ]

    feed_attrs = Map.new(Keyword.take(opts, [:label, :catalog_id]))
    {_feed, stops} = import_feed!(dir, name, agency, files, feed_attrs)
    stops["P1"]
  end

  defp import_feed!(dir, name, agency, files, feed_attrs \\ %{}) do
    zip =
      GtfsFixture.write!(Path.join(dir, "#{name}.zip"),
        agency: agency,
        files: [@every_day | files]
      )

    {:ok, feed} = Importer.import_feed(name, zip, today: @today, feed: feed_attrs)
    stops = Repo.all(from s in Stop, where: s.feed_id == ^feed.id)
    {feed, Map.new(stops, &{&1.stop_id, &1.id})}
  end

  # The fixture's one train calls at Station 1, 2 and 3 at 08:01, 08:02 and
  # 08:03, every day.
  defp import_tiny!(dir, opts \\ []) do
    zip =
      GtfsFixture.write!(Path.join(dir, "tiny.zip"),
        files: [
          {"calendar.txt",
           "service_id,monday,tuesday,wednesday,thursday,friday,saturday,sunday,start_date,end_date\n" <>
             "S1,1,1,1,1,1,1,1,20260101,20261231\n"}
        ]
      )

    {:ok, feed} =
      Importer.import_feed(
        Keyword.get(opts, :name, "tiny"),
        zip,
        Keyword.merge([today: @today], opts)
      )

    stops = Repo.all(from s in Stop, where: s.feed_id == ^feed.id)
    {feed, Map.new(stops, &{&1.stop_id, &1.id})}
  end

  # A feed of daily trains, T1, T2 and on, each given as its calls ({stop,
  # time}), returning its stops' ids.
  defp trains!(dir, type, trains) do
    stop_times =
      for {calls, train} <- Enum.with_index(trains, 1),
          {{stop, time}, seq} <- Enum.with_index(calls, 1),
          into: "trip_id,arrival_time,departure_time,stop_id,stop_sequence\n",
          do: "T#{train},#{time},#{time},#{stop},#{seq}\n"

    trips =
      for train <- 1..length(trains),
          into: "route_id,service_id,trip_id,direction_id,shape_id\n",
          do: "R1,S1,T#{train},0,SH1\n"

    files = [
      {"routes.txt",
       "route_id,agency_id,route_short_name,route_long_name,route_type\n" <>
         "R1,A1,T1,Tiny Line,#{type}\n"},
      {"trips.txt", trips},
      {"stop_times.txt", stop_times}
    ]

    {_feed, stops} = import_feed!(dir, "trains", "Tiny Rail", files, %{catalog_id: "mdb-9001"})
    stops
  end

  defp stub_trip_updates(updates) do
    entities =
      for {update, i} <- Enum.with_index(updates),
          do: {2, encode([{1, "e#{i}"}, {3, encode(update)}])}

    body = encode([{1, encode([{1, "2.0"}])} | entities])
    Req.Test.stub(Transitmaps.Realtime, &Plug.Conn.send_resp(&1, 200, body))
  end

  describe "a timetable without live times" do
    test "lists the next departures in time order, leaving out the last stop", %{tmp_dir: dir} do
      {_feed, stops} = import_tiny!(dir)

      result = Departures.list([stops["ST1"], stops["ST2"], stops["ST3"]], now: @now)

      assert %{timezone: "Europe/London", live: "none", timetable: "ok", updated_at: nil} = result
      assert result.now == @now
      assert [first, second | _] = result.departures

      assert %{
               time: time,
               scheduled: time,
               delay: nil,
               status: "scheduled",
               destination: "Station 3",
               platform: nil,
               line: %{name: "T1", agency: "Tiny Rail", category: "rail"}
             } = first

      assert time == ~U[2026-03-02 08:01:00Z] |> DateTime.to_unix()
      assert second.time == time + 60

      # Tomorrow's trains follow today's, and Station 3 (the end of the
      # line) has none.
      assert Enum.map(result.departures, & &1.time) ==
               Enum.sort(Enum.map(result.departures, & &1.time))

      assert Departures.list([stops["ST3"]], now: @now).departures == []
    end

    test "reads on to later days, and says when there are more", %{tmp_dir: dir} do
      {_feed, stops} = import_tiny!(dir)

      assert %{departures: [today, tomorrow], more: true} =
               Departures.list([stops["ST1"]], now: @now, limit: 2)

      assert tomorrow.time - today.time == 24 * 3600

      # After today's train has gone, the next is tomorrow's.
      after_train = ~U[2026-03-02 09:00:00Z] |> DateTime.to_unix()
      assert %{departures: [next]} = Departures.list([stops["ST1"]], now: after_train, limit: 1)
      assert next.time == ~U[2026-03-03 08:01:00Z] |> DateTime.to_unix()
    end

    test "lists a train that left its first station days ago", %{tmp_dir: dir} do
      stops = trains!(dir, 2, [[{"ST1", "08:00:00"}, {"ST2", "56:05:00"}, {"ST3", "58:00:00"}]])

      assert %{departures: [train | _]} = Departures.list([stops["ST2"]], now: @now)
      assert train.time == ~U[2026-03-02 08:05:00Z] |> DateTime.to_unix()
      assert train.service.date == "2026-02-28"
    end

    test "lists trains that arrive together once, and a slower one beside them", %{tmp_dir: dir} do
      stops =
        trains!(dir, 2, [
          [{"ST1", "08:01:00"}, {"ST3", "09:14:00"}],
          [{"ST1", "08:01:00"}, {"ST3", "09:18:00"}],
          [{"ST2", "07:20:00"}, {"ST1", "08:01:00"}, {"ST3", "09:10:00"}]
        ])

      assert %{departures: [one, two, tomorrow]} =
               Departures.list([stops["ST1"]], now: @now, limit: 3)

      assert one.time == two.time
      assert "T2" in [one.service.trip, two.service.trip]
      assert tomorrow.time == one.time + 24 * 3600
    end

    test "follows the clocks: London's summer time is an hour ahead of UTC", %{tmp_dir: dir} do
      {_feed, stops} = import_tiny!(dir, today: ~D[2026-06-01])

      assert %{departures: [departure | _]} =
               Departures.list([stops["ST1"]],
                 now: ~U[2026-06-01 06:00:00Z] |> DateTime.to_unix()
               )

      assert departure.time == ~U[2026-06-01 07:01:00Z] |> DateTime.to_unix()
    end

    test "says when the timetable has run out", %{tmp_dir: dir} do
      {_feed, stops} = import_tiny!(dir)
      much_later = ~U[2026-06-01 07:30:00Z] |> DateTime.to_unix()

      assert %{departures: [], timetable: "expired"} =
               Departures.list([stops["ST1"]], now: much_later)
    end

    test "has nothing for unknown stops" do
      assert %{departures: [], timetable: "none", live: "none", more: false} =
               Departures.list([-1])

      assert %{departures: []} = Departures.list([])
    end
  end

  describe "live times" do
    test "lay delays and cancellations over the timetable", %{tmp_dir: dir} do
      {_feed, stops} = import_tiny!(dir, feed: %{catalog_id: "mdb-9001"})

      stub_trip_updates([
        [
          {1, encode([{1, "T1"}, {3, "20260302"}])},
          {2, encode([{1, 2}, {4, "ST2"}, {3, encode([{1, 300}])}])}
        ]
      ])

      result = Departures.list([stops["ST1"], stops["ST2"]], now: @now)
      assert %{live: "live", updated_at: updated_at} = result
      assert is_integer(updated_at)

      [at_one, at_two | _] = result.departures
      scheduled_two = ~U[2026-03-02 08:02:00Z] |> DateTime.to_unix()

      # No word on Station 1, before the delay: as timetabled.
      assert %{status: "scheduled", delay: nil} = at_one
      assert %{status: "late", delay: 300, scheduled: ^scheduled_two} = at_two
      assert at_two.time == scheduled_two + 300

      # Tomorrow's train isn't today's.
      assert result.departures |> Enum.drop(2) |> Enum.all?(&(&1.status == "scheduled"))
    end

    test "carry a delay on to later stops, and mark cancelled trains", %{tmp_dir: dir} do
      {_feed, stops} = import_tiny!(dir, feed: %{catalog_id: "mdb-9001"})

      stub_trip_updates([
        [
          {1, encode([{1, "T1"}, {3, "20260302"}])},
          {2, encode([{1, 1}, {4, "ST1"}, {3, encode([{1, 30}])}])}
        ]
      ])

      assert %{departures: [%{status: "on_time", delay: 30}, %{status: "on_time", delay: 30} | _]} =
               Departures.list([stops["ST1"], stops["ST2"]], now: @now)

      stub_trip_updates([[{1, encode([{1, "T1"}, {4, 3}])}]])

      assert %{departures: [%{status: "cancelled", delay: nil} | _]} =
               Departures.list([stops["ST1"]], now: @now)
    end

    test "fall back to the timetable when the live feed can't be reached", %{tmp_dir: dir} do
      {_feed, stops} = import_tiny!(dir, feed: %{catalog_id: "mdb-9001"})
      Req.Test.stub(Transitmaps.Realtime, &Plug.Conn.send_resp(&1, 503, "down"))

      assert %{live: "unavailable", departures: [%{status: "scheduled"} | _]} =
               Departures.list([stops["ST1"]], now: @now)
    end
  end

  describe "each station's own time" do
    # Station 1 has a platform of its own zone, Station 2 takes its parent's,
    # Station 3 names a zone that is the feed's anyway.
    @zoned_stops {"stops.txt",
                  "stop_id,stop_name,stop_lat,stop_lon,location_type,parent_station,stop_timezone\n" <>
                    "P1,Station 1,51.50,-0.20,1,,\n" <>
                    "ST1,Platform,51.50,-0.20,0,P1,Europe/Brussels\n" <>
                    "P2,Station 2,51.52,-0.10,1,,Europe/Paris\n" <>
                    "ST2,Platform,51.52,-0.10,0,P2,\n" <>
                    "ST3,Station 3,51.54,0.00,0,,Europe/London\n"}

    test "is imported from stop_timezone, where it isn't the feed's", %{tmp_dir: dir} do
      {feed, _stops} = import_feed!(dir, "zoned", "Tiny Rail", [@zoned_stops])

      zones =
        Repo.all(from s in Stop, where: s.feed_id == ^feed.id, select: {s.stop_id, s.timezone})

      assert Map.new(zones) == %{"P1" => "Europe/Brussels", "P2" => "Europe/Paris", "ST3" => nil}
    end

    test "is the zone a board is shown in, the most common where they differ",
         %{tmp_dir: dir} do
      {_feed, stops} = import_feed!(dir, "zoned", "Tiny Rail", [@zoned_stops])

      assert %{timezone: "Europe/Brussels", departures: [first | _]} =
               Departures.list([stops["P1"]], now: @now)

      # The timetable still counts in the feed's zone.
      assert first.time == ~U[2026-03-02 08:01:00Z] |> DateTime.to_unix()

      assert %{timezone: "Europe/London"} = Departures.list([stops["ST3"]], now: @now)

      assert %{timezone: "Europe/Paris"} = Departures.list([stops["P2"]], now: @now)

      # Two stations in Brussels' zone to one in London's.
      Repo.update_all(from(s in Stop, where: s.id == ^stops["P2"]),
        set: [timezone: "Europe/Brussels"]
      )

      assert %{timezone: "Europe/Brussels"} =
               Departures.list(Map.values(stops), now: @now)
    end
  end

  describe "one train in two agencies' feeds" do
    test "is shown once, as the operator's own feed has it", %{tmp_dir: dir} do
      a = listing!(dir, "ns", "NS International", "Amsterdam Centraal", platform: "7")
      b = listing!(dir, "es", "Eurostar", "Amsterdam", label: "Éurostar")

      assert %{departures: [departure, tomorrow | _]} =
               Departures.list([a, b], now: @now)

      assert %{destination: "Amsterdam", line: %{agency: "Eurostar"}, platform: "7"} = departure
      assert tomorrow.time == departure.time + 24 * 3600
    end

    test "stays two when the destinations or the minutes differ", %{tmp_dir: dir} do
      a = listing!(dir, "ns", "NS International", "Amsterdam")
      b = listing!(dir, "es", "Eurostar", "Brussels")
      c = listing!(dir, "sn", "SNCB", "Amsterdam", time: "08:02:00")

      assert %{departures: departures} = Departures.list([a, b, c], now: @now, limit: 3)

      assert Enum.map(departures, & &1.line.agency) |> Enum.sort() ==
               ["Eurostar", "NS International", "SNCB"]
    end

    test "stays two when the runs don't end together", %{tmp_dir: dir} do
      a = listing!(dir, "nj", "NJ Transit", "New York", arrival: "09:20:00")
      b = listing!(dir, "am", "Amtrak", "New York")

      assert %{departures: departures} = Departures.list([a, b], now: @now, limit: 2)
      assert departures |> Enum.map(& &1.line.agency) |> Enum.sort() == ["Amtrak", "NJ Transit"]

      # A few minutes apart is one train timed by two agencies.
      c = listing!(dir, "va", "VIA Rail", "New York", arrival: "09:13:00")
      assert %{departures: [_one, tomorrow]} = Departures.list([b, c], now: @now, limit: 2)
      assert tomorrow.time > @now + 24 * 3600
    end

    test "keeps the copy with a live time", %{tmp_dir: dir} do
      a = listing!(dir, "ns", "NS International", "Amsterdam", catalog_id: "mdb-9001")
      b = listing!(dir, "es", "Eurostar", "Amsterdam", label: "Eurostar", platform: "3")

      stub_trip_updates([
        [
          {1, encode([{1, "T1"}, {3, "20260302"}])},
          {2, encode([{1, 1}, {4, "ST1"}, {3, encode([{1, 300}])}])}
        ]
      ])

      assert %{departures: [departure | _]} = Departures.list([a, b], now: @now)

      assert %{status: "late", line: %{agency: "NS International"}, platform: "3"} = departure
    end
  end

  test "the next train is listed first however late those before it run", %{tmp_dir: dir} do
    late = for minute <- 31..45, do: [{"ST1", "07:#{minute}:00"}, {"ST3", "08:30:00"}]
    stops = trains!(dir, 1, late ++ [[{"ST1", "08:40:00"}, {"ST3", "09:30:00"}]])

    # They leave from 09:01 on.
    stub_trip_updates(
      for train <- 1..15 do
        [
          {1, encode([{1, "T#{train}"}, {3, "20260302"}])},
          {2, encode([{1, 1}, {4, "ST1"}, {3, encode([{1, 5400}])}])}
        ]
      end
    )

    assert %{departures: [first | _], more: true} =
             Departures.list([stops["ST1"]], now: @now, limit: 10)

    assert first.service.trip == "T16"
  end

  test "turn-up trains are listed when they will leave, others in timetable order",
       %{tmp_dir: dir} do
    metro =
      listing!(dir, "metro", "Tiny Metro", "Metro end", type: 1, catalog_id: "mdb-9001")

    rail = listing!(dir, "rail", "Tiny Rail", "Rail end", time: "08:03:00")

    stub_trip_updates([
      [
        {1, encode([{1, "T1"}, {3, "20260302"}])},
        {2, encode([{1, 1}, {4, "ST1"}, {3, encode([{1, 300}])}])}
      ]
    ])

    assert %{departures: [first, second | _]} = Departures.list([metro, rail], now: @now)
    assert %{destination: "Rail end", turn_up: false} = first
    assert %{destination: "Metro end", turn_up: true, delay: 300} = second
  end

  describe "TfL's stations" do
    setup do
      feed =
        Repo.insert!(%Feed{name: "tfl", label: "Transport for London", timezone: "Europe/London"})

      stop =
        Repo.insert!(%Stop{
          feed_id: feed.id,
          stop_id: "940GZZLUKSX",
          name: "King's Cross St. Pancras",
          lat: 51.53,
          lon: -0.12,
          location_type: 1,
          categories: ["metro"],
          lines: [
            %{
              "name" => "Circle",
              "agency" => "Circle",
              "color" => "#FFD329",
              "category" => "metro"
            }
          ]
        })

      %{feed: feed, stop: stop}
    end

    test "list TfL's live arrivals, without trains that end there", %{stop: stop} do
      soon = DateTime.utc_now() |> DateTime.add(300) |> DateTime.truncate(:second)

      Req.Test.stub(Transitmaps.Realtime.Tfl, fn conn ->
        assert conn.request_path == "/StopPoint/940GZZLUKSX/Arrivals"

        Req.Test.json(conn, [
          %{
            "lineName" => "Circle",
            "modeName" => "tube",
            "destinationName" => "Edgware Road (Circle Line) Underground Station",
            "destinationNaptanId" => "940GZZLUERC",
            "platformName" => "Eastbound - Platform 2",
            "expectedArrival" => DateTime.to_iso8601(soon)
          },
          %{
            "lineName" => "Circle",
            "modeName" => "tube",
            "destinationName" => "King's Cross St. Pancras Underground Station",
            "destinationNaptanId" => "940GZZLUKSX",
            "expectedArrival" => DateTime.to_iso8601(soon)
          }
        ])
      end)

      assert %{live: "live", timetable: "none", departures: [departure]} =
               Departures.list([stop.id])

      assert departure == %{
               time: DateTime.to_unix(soon),
               scheduled: nil,
               delay: nil,
               status: "live",
               destination: "Edgware Road (Circle Line)",
               platform: "2",
               service: nil,
               turn_up: true,
               line: %{
                 name: "Circle",
                 agency: "Transport for London",
                 category: "metro",
                 color: "#FFD329"
               }
             }
    end

    test "say when TfL can't be reached", %{stop: stop} do
      Req.Test.stub(Transitmaps.Realtime.Tfl, &Plug.Conn.send_resp(&1, 500, "oops"))

      assert %{live: "unavailable", missing: ["Transport for London"], departures: []} =
               Departures.list([stop.id])
    end

    test "are asked for again when TfL's cache answers in XML", %{stop: stop} do
      soon = DateTime.utc_now() |> DateTime.add(300) |> DateTime.to_iso8601()
      {:ok, asked} = Agent.start_link(fn -> 0 end)

      Req.Test.stub(Transitmaps.Realtime.Tfl, fn conn ->
        # TfL knows no other address for a station than the plain one.
        assert conn.query_string == ""

        if Agent.get_and_update(asked, &{&1, &1 + 1}) < 2,
          do:
            conn
            |> Plug.Conn.put_resp_content_type("application/xml")
            |> Plug.Conn.send_resp(200, "<ArrayOfPrediction/>"),
          else:
            Req.Test.json(conn, [
              %{"lineName" => "Circle", "modeName" => "tube", "expectedArrival" => soon}
            ])
      end)

      assert %{live: "live", missing: [], departures: [%{line: %{name: "Circle"}}]} =
               Departures.list([stop.id])

      assert Agent.get(asked, & &1) == 3
    end

    test "say when only TfL can't be reached", %{stop: stop, tmp_dir: dir} do
      {_feed, stops} = import_tiny!(dir, feed: %{catalog_id: "mdb-9001"})
      stub_trip_updates([[{1, encode([{1, "T1"}, {3, "20260302"}])}]])

      Req.Test.stub(
        Transitmaps.Realtime.Tfl,
        &Plug.Conn.send_resp(&1, 200, "<ArrayOfPrediction/>")
      )

      assert %{live: "live", missing: ["Transport for London"], departures: [_ | _]} =
               Departures.list([stop.id, stops["ST1"]], now: @now)
    end

    test "are marked as having departures to show", %{feed: feed} do
      assert %{features: [%{properties: %{ids: [_id]}}]} =
               Gtfs.stop_feature_collection(["metro"], feed.id)
    end
  end

  test "station markers name the stops with departures", %{tmp_dir: dir} do
    {feed, stops} = import_tiny!(dir)

    ids =
      Gtfs.stop_feature_collection(["rail"], feed.id).features
      |> Map.new(&{&1.properties.name, &1.properties[:ids]})

    assert ids["Station 1"] == [stops["ST1"]]
    assert ids["Station 2"] == [stops["ST2"]]
    # The end of the line has no departures.
    assert ids["Station 3"] == nil
  end

  test "a re-import replaces the timetable", %{tmp_dir: dir} do
    {feed, _stops} = import_tiny!(dir)
    {again, _stops} = import_tiny!(dir)

    assert again.id == feed.id
    assert %{timezone: "Europe/London", timetable_from: ~D[2026-02-25]} = Repo.get!(Feed, feed.id)

    count = Repo.one(from d in "stop_departures", select: count())
    assert count == 2
  end
end
