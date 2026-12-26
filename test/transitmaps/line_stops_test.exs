defmodule Transitmaps.LineStopsTest do
  use Transitmaps.DataCase, async: true

  import Transitmaps.LineFixture, only: [line: 2]

  alias Transitmaps.{LineFixture, LineStops, Repo}
  alias Transitmaps.Gtfs.{Importer, Route}

  @moduletag :tmp_dir

  @red "#FF0000"
  @blue "#0000FF"

  # T1 runs from 1 to 5, with a branch from 3 to 7. T2 meets it at 3, which
  # makes that the first station read: trips there run both ways.
  @routes [{"T1", "FF0000"}, {"T2", "0000FF"}]
  @branched [
    {"T1", [1, 2, 3, 4, 5]},
    {"T1", [1, 2, 3, 4, 5]},
    {"T1", [5, 4, 3, 2, 1]},
    {"T1", [2, 3, 4]},
    {"T1", [1, 3, 5]},
    {"T1", [7, 6, 3, 2, 1]},
    {"T1", [7, 6, 3, 2, 1]},
    {"T1", [1, 2, 3, 6, 7]},
    {"T2", [3, 8]}
  ]

  defp names(stations), do: Enum.map(stations, & &1.name)
  defp numbered(numbers), do: Enum.map(numbers, &"Station #{&1}")

  test "a branched line gives a route per branch, the rest folded in", %{tmp_dir: dir} do
    feed = LineFixture.import!(dir, "branched", @routes, @branched)

    assert {:ok, result} = LineStops.show(feed.id, line("T1", @red))
    assert %{name: "T1", agency: "Tiny Rail", category: "rail", color: @red} = result
    assert Map.has_key?(result, :long_name)

    # The short working, the express and the way back are on these two.
    assert [main, branch] = result.routes
    assert %{from: "Station 1", to: "Station 5", via: nil} = main
    assert names(main.stops) == numbered(1..5)
    # Most of the branch's trips run towards Station 1.
    assert %{from: "Station 7", to: "Station 1", via: nil} = branch
    assert names(branch.stops) == numbered([7, 6, 3, 2, 1])
    assert main.trips >= branch.trips

    assert names(result.stations) == numbered(1..7)
    assert %{id: id, lng: lng, lat: lat} = hd(result.stations)
    assert is_integer(id) and is_float(lng) and is_float(lat)
    assert hd(main.stops) == hd(result.stations)
  end

  test "a line of another name isn't mixed in", %{tmp_dir: dir} do
    feed = LineFixture.import!(dir, "other", @routes, @branched)

    assert {:ok, result} = LineStops.show(feed.id, line("T2", @blue))
    assert [%{stops: stops}] = result.routes
    assert Enum.sort(names(stops)) == numbered([3, 8])
    assert names(result.stations) == numbered([3, 8])
  end

  test "two routes with the same ends are told apart by a stop", %{tmp_dir: dir} do
    feed =
      LineFixture.import!(dir, "loop", [{"T1", "FF0000"}], [
        {"T1", [1, 2, 4]},
        {"T1", [1, 2, 4]},
        {"T1", [1, 3, 4], "Station 4 via 3"}
      ])

    assert {:ok, %{routes: [first, second]}} = LineStops.show(feed.id, line("T1", @red))
    assert {first.from, first.to, first.via} == {"Station 1", "Station 4", "Station 2"}
    assert {second.from, second.to, second.via} == {"Station 1", "Station 4", "Station 3"}
  end

  test "trains to one place by two ways are both followed", %{tmp_dir: dir} do
    trips = [{"T1", [1, 2, 5]}, {"T1", [3, 4, 5]}]
    feed = LineFixture.import!(dir, "ways", [{"T1", "FF0000"}], trips)

    assert {:ok, %{routes: routes}} = LineStops.show(feed.id, line("T1", @red))

    assert routes |> Enum.map(&names(&1.stops)) |> Enum.sort() ==
             [numbered([1, 2, 5]), numbered([3, 4, 5])]
  end

  test "an operator's trains without a path are followed as well", %{tmp_dir: dir} do
    avanti = "Avanti West Coast"
    routes = [{"T1", "004354"}, {"T2", "004354"}]
    trips = [{"T1", [1, 2, 3]}, {"T2", [3, 4, 5]}]
    feed = LineFixture.import!(dir, "operator", routes, trips, agency: avanti)

    Repo.update_all(from(r in Route, where: r.feed_id == ^feed.id and r.route_id == "T2"),
      set: [geometry: nil]
    )

    assert {:ok, result} =
             LineStops.show(feed.id, %{line(avanti, "#004354") | agency: avanti})

    assert names(result.stations) == numbered(1..5)

    assert Enum.map(result.routes, &names(&1.stops)) |> Enum.sort() ==
             [numbered(1..3), numbered(3..5)]
  end

  test "without a timetable there are only the stations", %{tmp_dir: dir} do
    feed =
      LineFixture.import!(dir, "untimed", [{"T1", "FF0000"}], [{"T1", [1, 2]}], calendar: false)

    assert {:ok, %{routes: [], stations: stations}} = LineStops.show(feed.id, line("T1", @red))
    assert names(stations) == numbered(1..2)
  end

  test "a bus line has neither routes nor stations" do
    {:ok, feed} = Importer.persist_rows("buses", "test", [bus_route()], [bus_stop()])

    assert {:ok, %{routes: [], stations: []}} =
             LineStops.show(feed.id, %{
               category: "bus",
               agency: "Tiny Bus",
               name: "9",
               color: @red
             })
  end

  test "a line the feed doesn't draw is not found", %{tmp_dir: dir} do
    feed = LineFixture.import!(dir, "missing", @routes, @branched)

    for wanted <- [line("T3", @red), line("T1", @blue), %{line("T1", @red) | category: "metro"}] do
      assert LineStops.show(feed.id, wanted) == {:error, :not_found}
    end

    assert LineStops.show(feed.id + 1_000, line("T1", @red)) == {:error, :not_found}
  end

  defp bus_route do
    %{
      route_id: "9",
      agency_name: "Tiny Bus",
      short_name: "9",
      long_name: nil,
      route_type: 3,
      category: "bus",
      color: @red,
      text_color: "#FFFFFF",
      geometry: %{"type" => "MultiLineString", "coordinates" => [[[-0.2, 51.5], [-0.1, 51.5]]]}
    }
  end

  defp bus_stop do
    %{stop_id: "B1", name: "Bus stop", lat: 51.5, lon: -0.2, location_type: 0, route_ids: ["9"]}
  end

  describe "TfL" do
    # Alpha to Delta, with Bravo an interchange imported under its hub id.
    @stations [
      {"940GZZLUAAA", "Alpha"},
      {"HUBBBB", "Bravo"},
      {"940GZZLUCCC", "Charlie"},
      {"940GZZLUDDD", "Delta"}
    ]
    @stops ["940GZZLUAAA", "940GZZLUBBB", "940GZZLUCCC", "940GZZLUDDD"]

    setup do
      route = %{
        bus_route()
        | route_id: "tfl:bakerloo",
          agency_name: "Transport for London",
          short_name: "Bakerloo",
          route_type: 1,
          category: "metro"
      }

      stations =
        for {id, name} <- @stations do
          %{bus_stop() | stop_id: id, name: name, location_type: 1, route_ids: [route.route_id]}
        end

      {:ok, feed} = Importer.persist_rows("tfl", "https://api.tfl.gov.uk", [route], stations)
      wanted = %{category: "metro", agency: "Transport for London", name: "Bakerloo", color: @red}
      %{feed: feed, wanted: wanted}
    end

    defp stub_orders(orders) do
      Req.Test.stub(Transitmaps.Realtime.Tfl, fn conn ->
        assert conn.request_path == "/Line/bakerloo/Route/Sequence/all"

        points =
          for id <- @stops do
            %{
              "id" => id,
              "topMostParentId" => if(id == "940GZZLUBBB", do: "HUBBBB", else: id)
            }
          end

        Req.Test.json(conn, %{
          "orderedLineRoutes" => Enum.map(orders, &%{"naptanIds" => &1}),
          "stopPointSequences" => [%{"stopPoint" => points}]
        })
      end)
    end

    test "takes the orders TfL publishes", %{feed: feed, wanted: wanted} do
      stub_orders([Enum.take(@stops, 3), @stops, Enum.reverse(@stops)])

      assert {:ok, %{routes: [route]} = result, true} = LineStops.look_up(feed.id, wanted)
      assert names(route.stops) == ~w(Alpha Bravo Charlie Delta)
      assert {route.from, route.to, route.trips} == {"Alpha", "Delta", 3}
      assert names(result.stations) == ~w(Alpha Bravo Charlie Delta)
    end

    test "without TfL there are only the stations, and the answer isn't complete",
         %{feed: feed, wanted: wanted} do
      Req.Test.stub(Transitmaps.Realtime.Tfl, &Plug.Conn.send_resp(&1, 500, ""))

      assert {:ok, %{routes: [], stations: [_, _, _, _]}, false} =
               LineStops.look_up(feed.id, wanted)
    end
  end
end
