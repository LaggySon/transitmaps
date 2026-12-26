defmodule Transitmaps.StationsTest do
  use Transitmaps.DataCase, async: true

  alias Transitmaps.Gtfs.{Feed, Stop}
  alias Transitmaps.{Search, Stations}

  setup do
    rail = Repo.insert!(%Feed{name: "stations-rail"})
    metro = Repo.insert!(%Feed{name: "stations-metro"})

    stop = fn feed, id, name, {lon, lat}, categories ->
      Repo.insert!(%Stop{
        feed_id: feed.id,
        stop_id: id,
        name: name,
        lon: lon,
        lat: lat,
        categories: categories,
        lines: []
      })
    end

    # One station listed twice by one agency (its platforms) and once by
    # another, a bus stop of the same name, and a different station.
    stop.(rail, "1", "Zürich HB", {8.540, 47.378}, ["rail"])
    stop.(rail, "2", "Zürich HB", {8.541, 47.377}, ["rail"])
    stop.(metro, "1", "Zürich HB", {8.539, 47.378}, ["tram"])
    stop.(metro, "2", "Zürich HB", {8.538, 47.379}, ["bus"])
    stop.(rail, "3", "Zürich Oerlikon", {8.544, 47.411}, ["rail"])
    %{rail: rail, metro: metro}
  end

  # Best first, the way `Transitmaps.Finder` orders them.
  defp search(query) do
    query
    |> Search.words()
    |> Stations.matches(nil)
    |> Enum.sort_by(fn {rank, station} -> {rank, -station.lines, station.name} end)
    |> Enum.map(&elem(&1, 1))
  end

  test "shows a tidy name, and keeps the feed's own for the map", %{rail: rail} do
    Repo.insert!(%Stop{
      feed_id: rail.id,
      stop_id: "4",
      name: "NEWARK PENN STATION",
      lon: -74.164,
      lat: 40.734,
      categories: ["rail"],
      lines: []
    })

    assert [%{name: "Newark Penn Station", stop_name: "NEWARK PENN STATION"}] =
             search("newark")
  end

  test "finds stations by name, without accents, one entry per place" do
    assert [%{name: "Zürich HB", categories: ["tram", "rail"]}, %{name: "Zürich Oerlikon"}] =
             search("zurich")

    assert [%{name: "Zürich HB"}] = search("zurich hb")
    assert search("geneva") == []
  end

  test "joins stations as the map does: by names that agree, close by", %{rail: rail} do
    for {id, name, lon} <- [
          {"v1", "London Victoria", -0.1440},
          {"v2", "Victoria", -0.1445},
          {"a", "23 St", -0.2000},
          {"b", "23 St", -0.2060}
        ] do
      Repo.insert!(%Stop{
        feed_id: rail.id,
        stop_id: id,
        name: name,
        lon: lon,
        lat: 51.495,
        categories: ["metro"],
        lines: [%{name: "10", category: "metro"}, %{name: "2", category: "metro"}]
      })
    end

    assert [%{name: "Victoria", place: "London, United Kingdom", line_names: ["2", "10"]}] =
             search("victoria")

    assert [_, _] = search("23 st")
  end

  test "lists the stations in view that the map shows", %{rail: rail, metro: metro} do
    view = [[8.5, 47.3], [8.6, 47.45]]

    assert {2, [%{name: "Zürich HB"}, _]} = Stations.in_view(view, ["rail"], MapSet.new())
    assert {1, [%{name: "Zürich HB"}]} = Stations.in_view(view, ["tram"], MapSet.new())
    # Trams are the other agency's.
    assert {1, [%{name: "Zürich HB"}]} = Stations.in_view(view, ["tram"], MapSet.new([rail.id]))
    assert {0, []} = Stations.in_view(view, ["rail"], MapSet.new([rail.id]))
    assert {0, []} = Stations.in_view(view, ["tram"], MapSet.new([metro.id]))
  end
end
