defmodule Transitmaps.FinderTest do
  # Reads the fixture catalog loaded at application start
  # (see `config/test.exs`).
  use Transitmaps.DataCase, async: true

  alias Transitmaps.{Agencies, Finder, Lines}
  alias Transitmaps.Gtfs.{Feed, Route, Stop}

  @london [[-0.3, 51.4], [0.0, 51.6]]
  @manchester [[-2.4, 53.4], [-2.1, 53.55]]

  setup do
    london = feed("london", "London Lines", [[-0.5, 51.3], [0.3, 51.7]])
    north = feed("north", "Northern Trams", [[-2.6, 53.3], [-2.0, 53.6]])

    stop(london, "Paris Gardens", {-0.105, 51.507}, ["rail"], ["Thames"])
    stop(london, "Victoria", {-0.1445, 51.4952}, ["metro"], ["Victoria", "Circle"])
    stop(north, "Victoria", {-2.2426, 53.4874}, ["tram"], ["Bury"])
    # Two stations of one name, too far apart to be one.
    stop(london, "High Street", {-0.100, 51.520}, ["metro"], ["Central"])
    stop(london, "High Street", {-0.130, 51.520}, ["metro"], ["Northern"])

    route(london, "1", "metro", "Northern", [[-0.20, 51.45], [-0.10, 51.58]])
    route(london, "2", "metro", "7", [[-0.20, 51.50], [-0.05, 51.50]])

    %{london: london, north: north}
  end

  defp feed(name, label, [[west, south], [east, north]]) do
    Repo.insert!(%Feed{
      name: name,
      label: label,
      min_lon: west,
      min_lat: south,
      max_lon: east,
      max_lat: north
    })
  end

  defp stop(feed, name, {lon, lat}, categories, lines) do
    [category | _] = categories

    Repo.insert!(%Stop{
      feed_id: feed.id,
      stop_id: "#{name} #{lon}",
      name: name,
      lon: lon,
      lat: lat,
      categories: categories,
      lines: Enum.map(lines, &%{name: &1, agency: feed.label, category: category, color: nil})
    })
  end

  defp route(feed, id, category, name, path, agency \\ nil) do
    Repo.insert!(%Route{
      feed_id: feed.id,
      route_id: id,
      agency_name: agency || feed.label,
      short_name: name,
      category: category,
      route_type: 1,
      color: "#000000",
      geometry: %{"type" => "MultiLineString", "coordinates" => [path]}
    })
  end

  defp context(view),
    do: %{view: view, feeds: Agencies.list_feeds(), packages: Agencies.packages()}

  defp search(query, view \\ nil), do: Finder.search(query, context(view))

  defp results(found, kind) do
    for %{kind: ^kind, results: results} <- found.groups, result <- results, do: result
  end

  test "puts the group with the best match first" do
    found = search("paris")

    assert [:city, :station | _] = Enum.map(found.groups, & &1.kind)
    assert [%{name: "Paris", meta: "France"} | _] = results(found, :city)
    assert length(results(found, :city)) == 3

    assert [%{name: "Paris Gardens", meta: "London, United Kingdom · Regional rail"}] =
             results(found, :station)

    refute found.close?
  end

  test "lists a nearby station before a far one of the same name" do
    assert [%{meta: "London, United Kingdom · Metro"} | _] =
             "victoria" |> search(@london) |> results(:station)

    assert [%{meta: "Manchester, United Kingdom · Tram"} | _] =
             "victoria" |> search(@manchester) |> results(:station)

    # The station in view beats the city of the same name elsewhere.
    assert [%{kind: :station} | _] = search("victoria", @london).groups
  end

  test "tells stations that read the same apart by their lines" do
    metas = "high street" |> search() |> results(:station) |> Enum.map(& &1.meta)

    assert Enum.sort(metas) == [
             "London, United Kingdom · Metro · Central",
             "London, United Kingdom · Metro · Northern"
           ]
  end

  test "finds lines and agencies" do
    assert [%{name: "Northern", meta: "Metro · London Lines", entry: entry}] =
             "northern line" |> search(@london) |> results(:line)

    assert Lines.bounds(entry) == [[-0.2, 51.45], [-0.1, 51.58]]

    assert [%{name: "Northern Trams", meta: "On the map"}] =
             "northern trams" |> search() |> results(:agency)

    assert [%{meta: "Boston, Massachusetts, United States"}] =
             "mbta" |> search() |> results(:agency)

    assert [%{name: "San Francisco Bay Area", meta: "2 agencies · California, United States"}] =
             "bay area" |> search() |> results(:package)
  end

  test "rail from the national feed is National Rail, other rail is regional", %{london: london} do
    path = [[-0.20, 51.52], [-0.05, 51.52]]
    britain = feed("gb-rail", "National Rail", [[-6.0, 50.0], [2.0, 58.0]])

    route(britain, "8", "rail", "Thameslink", path, "Thameslink")
    route(london, "9", "rail", "Chiltern", path, "Chiltern")

    assert [%{meta: "National Rail"}] = "thameslink" |> search(@london) |> results(:line)
    assert [%{meta: "Regional rail"}] = "chiltern" |> search(@london) |> results(:line)
  end

  test "a station's rail is National Rail where a British feed runs it" do
    britain = feed("gb-rail", "National Rail", [[-6.0, 50.0], [2.0, 58.0]])
    eurostar = feed("eurostar", "Eurostar", [[-0.2, 48.0], [5.0, 52.0]])

    # Both agencies' trains, then the British feed's bus beside a foreign train.
    stop(britain, "Ebbsfleet", {0.32, 51.44}, ["rail"], ["Southeastern"])
    stop(eurostar, "Ebbsfleet", {0.32, 51.44}, ["rail"], ["Eurostar"])
    stop(britain, "Frethun", {1.81, 50.90}, ["bus"], ["Replacement"])
    stop(eurostar, "Frethun", {1.81, 50.90}, ["rail"], ["Eurostar"])

    assert [%{meta: ebbsfleet}] = "ebbsfleet" |> search() |> results(:station)
    assert ebbsfleet =~ "National Rail"
    assert [%{meta: frethun}] = "frethun" |> search() |> results(:station)
    assert frethun =~ "Regional rail"
  end

  test "lists a line that is in two agencies' data once", %{london: london, north: north} do
    path = [[-0.20, 51.52], [-0.05, 51.52]]
    britain = feed("gb-rail", "National Rail", [[-6.0, 50.0], [2.0, 58.0]])

    route(london, "3", "rail", "Elizabeth line", path)
    route(britain, "4", "rail", nil, path, "Elizabeth line")
    route(britain, "5", "metro", "Northern", path, "London Lines")
    # Its namesake in another city is another line.
    route(north, "6", "metro", "Northern", [[-2.3, 53.4], [-2.1, 53.4]])

    assert [%{name: "Elizabeth line", meta: "Regional rail · London Lines"}] =
             "elizabeth" |> search(@london) |> results(:line)

    assert ["Metro · London Lines", "Metro · Northern Trams"] =
             "northern" |> search(@london) |> results(:line) |> Enum.map(& &1.meta)
  end

  test "offers close spellings only when nothing else matches" do
    found = search("victorai", @london)

    assert found.close?
    assert [%{name: "Victoria"} | _] = results(found, :station)
    refute search("victoria", @london).close?
    assert search("qqqqzzzz") == %{groups: [], close?: false}
  end

  test "takes a single character only as the name of a line where the map is" do
    assert [%{kind: :line, results: [%{name: "7"}]}] = search("7", @london).groups
    assert search("7", @manchester).groups == []
    assert search("7").groups == []
    assert search("v", @london).groups == []
  end

  test "lists the stations in view in an empty box", %{london: london} do
    assert %{stations: {4, [%{name: "Victoria"} | _]}} =
             listed = Finder.nearby(context(@london), ~w(metro rail), MapSet.new())

    refute Map.has_key?(listed, :agencies)

    assert %{stations: {0, []}, agencies: []} =
             Finder.nearby(context(@london), ~w(metro rail), MapSet.new([london.id]))
  end

  test "searches a pasted text by its first few words" do
    text = "victoria" <> String.duplicate(" a", 9)

    assert search(text <> " qqqqzzzz").groups == search(text).groups
    assert search("qqqqzzzz " <> text).groups == []
  end

  test "offers agencies where no station is in view" do
    assert %{stations: {0, []}, agencies: []} =
             Finder.nearby(context([[10.0, 10.0], [11.0, 11.0]]), ~w(metro), MapSet.new())

    assert %{stations: {0, []}, agencies: []} =
             Finder.nearby(context(nil), ~w(metro), MapSet.new())

    # One that is on the map doesn't keep the others from being offered.
    iceland = [[-21.8, 64.1], [-18.0, 65.5]]

    assert %{agencies: [%{name: "Island Coaches"}]} =
             Finder.nearby(context(iceland), [], MapSet.new())

    Repo.insert!(%Feed{
      name: "island",
      catalog_id: "mdb-9201",
      min_lon: -25.0,
      min_lat: 63.0,
      max_lon: -13.0,
      max_lat: 67.0
    })

    assert %{agencies: [%{name: "Harbour Trams"}]} =
             Finder.nearby(context(iceland), [], MapSet.new())
  end

  test "says once when several agencies' stations are listed" do
    on_exit(fn ->
      for list <- [Transitmaps.Stations, Lines], do: :persistent_term.erase({Finder, list})
    end)

    Finder.subscribe()
    for _agency <- 1..2, do: send(self(), :feeds_changed)

    assert {:noreply, _} = Finder.handle_info(:feeds_changed, nil)
    assert_received :search_lists_changed
    refute_received :feeds_changed

    # The same lists again are no news.
    Finder.handle_info(:feeds_changed, nil)
    refute_received :search_lists_changed
  end
end
