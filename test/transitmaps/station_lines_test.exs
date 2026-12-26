defmodule Transitmaps.StationLinesTest do
  use Transitmaps.DataCase, async: true

  alias Transitmaps.Gtfs
  alias Transitmaps.Gtfs.{Feed, Route, Stop}

  setup do
    feed = Repo.insert!(%Feed{name: "gb-rail"})
    track = %{"type" => "MultiLineString", "coordinates" => [[[-0.12, 51.53], [-0.1, 51.6]]]}

    route = fn id, long_name, category, geometry ->
      Repo.insert!(%Route{
        feed_id: feed.id,
        route_id: id,
        agency_name: "London North Eastern Railway",
        long_name: long_name,
        route_type: 2,
        category: category,
        color: "#CE0D2D",
        geometry: geometry
      })
    end

    route.("1", "London Kings Cross - Leeds", "rail", track)
    route.("2", "London Kings Cross - Hull", "rail", track)
    route.("3", "Leeds - York", "bus", nil)

    stop = fn id, name, lon, entries ->
      Repo.insert!(%Stop{
        feed_id: feed.id,
        stop_id: id,
        name: name,
        lat: 51.53,
        lon: lon,
        categories: entries |> Enum.map(&elem(&1, 1)) |> Enum.uniq(),
        lines:
          for {line, category} <- entries do
            %{
              "name" => line,
              "agency" => "London North Eastern Railway",
              "category" => category,
              "color" => "#CE0D2D"
            }
          end
      })
    end

    stop.("A", "London Kings Cross", -0.123, [
      {"London Kings Cross - Leeds", "rail"},
      {"London Kings Cross - Hull", "rail"},
      {"Leeds - York", "bus"}
    ])

    stop.("B", "Replacement Bus Stop", -0.2, [{"Leeds - York", "bus"}])

    %{feed: feed}
  end

  test "stations list the lines the map draws, and no replacement buses", %{feed: feed} do
    [line] = Gtfs.route_feature_collection(["rail"], feed.id).features

    assert [%{properties: properties}] =
             Gtfs.stop_feature_collection(["rail", "bus"], feed.id).features

    assert properties.name == "London Kings Cross"
    assert properties.categories == ["rail"]
    assert properties.interchange == 1
    assert [listed] = properties.lines

    assert Map.take(listed, [:name, :agency, :category, :color]) ==
             Map.take(line.properties, [:name, :agency, :category, :color])
  end

  test "a route that isn't drawn keeps its own name", %{feed: feed} do
    Repo.delete_all(Route)

    assert [%{properties: %{lines: lines}}] =
             Gtfs.stop_feature_collection(["rail"], feed.id).features

    assert Enum.map(lines, & &1.name) == [
             "London Kings Cross - Leeds",
             "London Kings Cross - Hull"
           ]
  end
end
