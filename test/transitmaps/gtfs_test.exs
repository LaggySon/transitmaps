defmodule Transitmaps.GtfsTest do
  use ExUnit.Case, async: true

  alias Transitmaps.Geometry
  alias Transitmaps.Gtfs
  alias Transitmaps.Gtfs.Stop
  alias Transitmaps.Gtfs.RouteTypes
  alias Transitmaps.Gtfs.TflImporter

  describe "TflImporter.line_coordinates/4" do
    test "joins ordered OSM way members into continuous line geometry" do
      relations = [
        tfl_relation([
          way([[-0.60, 51.50], [-0.59, 51.50]]),
          way([[-0.58, 51.50], [-0.59, 51.50]]),
          way([[-0.58, 51.50], [-0.57, 51.50]])
        ])
      ]

      assert [[[-0.60, 51.50], [-0.59, 51.50], [-0.58, 51.50], [-0.57, 51.50]]] =
               TflImporter.line_coordinates(central_line(), "tube", relations, central_stations())
    end

    test "rejects similarly named non-TfL relations and geometry outside the line's stations" do
      valid =
        tfl_relation([
          way([[-0.60, 51.50], [-0.55, 51.51]]),
          way([[-0.55, 51.51], [-0.50, 51.52]])
        ])

      national_rail = %{
        "tags" => %{
          "route" => "train",
          "name" => "Slough to Windsor & Eton Central",
          "network" => "National Rail",
          "operator" => "Great Western Railway"
        },
        "members" => [way([[-2.60, 51.45], [-2.58, 51.46]])]
      }

      mislabeled_tfl =
        tfl_relation([
          way([[-2.60, 51.45], [-2.58, 51.46]]),
          way([[-0.50, 51.52], [-0.45, 51.53]])
        ])

      assert coordinates =
               TflImporter.line_coordinates(
                 central_line(),
                 "tube",
                 [national_rail, mislabeled_tfl, valid],
                 central_stations()
               )

      assert coordinates == [
               [[-0.50, 51.52], [-0.45, 51.53]],
               [[-0.60, 51.50], [-0.55, 51.51], [-0.50, 51.52]]
             ]

      refute Enum.any?(List.flatten(coordinates), &(&1 == -2.60))
    end

    test "accepts the Elizabeth line's current National Rail OSM tags" do
      relations = [
        %{
          "tags" => %{
            "route" => "train",
            "ref" => "Elizabeth",
            "name" => "Elizabeth line: Paddington → Abbey Wood",
            "network" => "National Rail",
            "network:metro" => "Elizabeth line",
            "operator" => "GTS Rail Operations"
          },
          "members" => [way([[-0.18, 51.52], [0.12, 51.49]])]
        }
      ]

      line = %{"id" => "elizabeth", "name" => "Elizabeth line"}

      stations = [
        %{"lon" => -0.18, "lat" => 51.52},
        %{"lon" => 0.12, "lat" => 51.49}
      ]

      assert [[[-0.18, 51.52], [0.12, 51.49]]] =
               TflImporter.line_coordinates(line, "elizabeth-line", relations, stations)
    end
  end

  describe "RouteTypes.category/1" do
    test "maps basic GTFS route types" do
      assert RouteTypes.category(0) == "tram"
      assert RouteTypes.category(1) == "metro"
      assert RouteTypes.category(2) == "rail"
      assert RouteTypes.category(3) == "bus"
      assert RouteTypes.category(4) == "ferry"
    end

    test "maps extended route types" do
      assert RouteTypes.category(101) == "intercity"
      assert RouteTypes.category(106) == "rail"
      assert RouteTypes.category(200) == "coach"
      assert RouteTypes.category(401) == "metro"
      assert RouteTypes.category(700) == "bus"
      assert RouteTypes.category(900) == "tram"
    end

    test "unknown types fall back to other" do
      assert RouteTypes.category(9999) == "other"
      assert RouteTypes.category(nil) == "other"
    end

    test "every category has a default color" do
      for category <- RouteTypes.categories() do
        assert RouteTypes.default_color(category) =~ ~r/^#[0-9A-F]{6}$/
      end
    end
  end

  defp central_line, do: %{"id" => "central", "name" => "Central"}

  defp central_stations do
    [
      %{"lon" => -0.61, "lat" => 51.49},
      %{"lon" => 0.11, "lat" => 51.69}
    ]
  end

  defp tfl_relation(members) do
    %{
      "tags" => %{
        "route" => "subway",
        "ref" => "Central",
        "name" => "Central line",
        "network" => "London Underground",
        "operator" => "Transport for London"
      },
      "members" => members
    }
  end

  defp way(coordinates) do
    %{
      "type" => "way",
      "geometry" => Enum.map(coordinates, fn [lon, lat] -> %{"lon" => lon, "lat" => lat} end)
    }
  end

  describe "Gtfs.sanitize_categories/1" do
    test "keeps only known categories" do
      assert Gtfs.sanitize_categories("rail,metro,junk") == ["rail", "metro"]
    end

    test "handles empty and non-string input" do
      assert Gtfs.sanitize_categories("") == []
      assert Gtfs.sanitize_categories(nil) == []
      assert Gtfs.sanitize_categories(%{}) == []
    end

    test "deduplicates" do
      assert Gtfs.sanitize_categories("bus,bus") == ["bus"]
    end
  end

  describe "Gtfs.merge_colocated_stops/1" do
    test "combines lines and categories from colocated operator feeds" do
      amtrak = %Stop{
        name: "New York Penn Station",
        lat: 40.7505,
        lon: -73.99342,
        categories: ["intercity"],
        lines: [%{name: "Northeast Regional", agency: "Amtrak", color: "#006DB8"}]
      }

      nj_transit = %Stop{
        name: "Penn Station New York",
        lat: 40.7506,
        lon: -73.99344,
        categories: ["rail"],
        lines: [%{name: "Northeast Corridor", agency: "NJ Transit", color: "#F06824"}]
      }

      assert [station] = Gtfs.merge_colocated_stops([amtrak, nj_transit])
      assert Enum.sort(station.categories) == ["intercity", "rail"]
      assert length(station.lines) == 2
    end

    test "names a station after itself, not the busier bus stop outside it" do
      station = %Stop{
        name: "Kendall/MIT",
        lat: 42.36249,
        lon: -71.08617,
        categories: ["metro"],
        lines: [%{name: "Red Line", agency: "MBTA", category: "metro", color: "#DA291C"}]
      }

      bus_stop = %Stop{
        name: "Main St @ Kendall Station - Red Line",
        lat: 42.36252,
        lon: -71.08620,
        categories: ["bus"],
        lines:
          for(
            n <- ~w(64 68 85 CT2),
            do: %{name: n, agency: "MBTA", category: "bus", color: "#FFC72C"}
          )
      }

      assert [%{name: "Kendall/MIT"}] = Gtfs.merge_colocated_stops([bus_stop, station])
    end

    test "does not combine stations that are genuinely apart" do
      first = %Stop{name: "First", lat: 40.0, lon: -74.0, categories: ["rail"], lines: []}
      second = %Stop{name: "Second", lat: 40.01, lon: -74.01, categories: ["rail"], lines: []}

      assert length(Gtfs.merge_colocated_stops([first, second])) == 2
    end

    test "combines an interchange whose entrances straddle a grid boundary" do
      # Three points along one complex: each hop is short, but it spans
      # further than any single rounding cell would hold, which is what used
      # to draw it as three separate dots.
      stops =
        for {lat, lon} <- [{51.5320, -0.1263}, {51.5308, -0.1238}, {51.5304, -0.1237}] do
          station("King's Cross", lat, lon)
        end

      assert [merged] = Gtfs.merge_colocated_stops(stops)

      # The single marker sits between the entrances it now stands for.
      assert_in_delta merged.lat, 51.5311, 0.0005
      assert_in_delta merged.lon, -0.1246, 0.0005
    end

    test "keeps differently named stations apart, however busy the stretch" do
      times_square = station("Times Sq-42 St", 40.75529, -73.98705)
      bryant_park = station("42 St-Bryant Pk", 40.75422, -73.98457)

      assert [%{name: "Times Sq-42 St"}, %{name: "42 St-Bryant Pk"}] =
               Gtfs.merge_colocated_stops([times_square, bryant_park])
    end

    test "leaves St Pancras and King's Cross two stations within one feed" do
      st_pancras = station("London St Pancras International", 51.5320, -0.1263)
      tube = station("King's Cross St Pancras", 51.5308, -0.1238)
      kings_cross = station("London Kings Cross", 51.5304, -0.1237)

      # The Tube station is all but on top of King's Cross and says all its
      # name does; St Pancras is too far off for a name that only overlaps.
      assert [%{name: "London St Pancras International"}, %{name: "King's Cross St Pancras"}] =
               Gtfs.merge_colocated_stops([st_pancras, tube, kings_cross])
    end

    test "joins names that only overlap when they are all but on top of one another" do
      full = station("Grand Central-42 St", 40.75175, -73.97648)
      short = station("Grand Central", 40.75215, -73.97648)

      assert [merged] = Gtfs.merge_colocated_stops([short, full])
      assert merged.name == "Grand Central-42 St"
      assert merged.names == ["Grand Central", "Grand Central-42 St"]
      assert merged.words == "42 central grand st"
      assert merged.core == "42 central grand st"

      # About 140 m apart: too far for names that differ.
      assert length(Gtfs.merge_colocated_stops([full, %{short | lat: 40.7530}])) == 2
    end

    test "reaches as far north and south as east and west, wherever it is" do
      for step <- 0..20 do
        lat = 40.7 + step * 0.0007
        south = station("Canal St", lat, -74.0053)

        assert [_joined] =
                 Gtfs.merge_colocated_stops([south, station("Canal St", lat + 0.0022, -74.0053)])

        assert [_south, _north] =
                 Gtfs.merge_colocated_stops([south, station("Canal St", lat + 0.0023, -74.0053)])
      end
    end

    test "gives a bus stop to the nearest station, without linking two" do
      west = station("West", 51.5000, -0.1000)
      east = station("East", 51.5000, -0.0989)

      bus_stop = %Stop{
        name: "Between Stn",
        lat: 51.5000,
        lon: -0.0995,
        categories: ["bus"],
        lines: [%{name: "12", agency: "Buses", category: "bus", color: "#FF9500"}]
      }

      assert [%{name: "West"} = west, %{name: "East"} = east] =
               Gtfs.merge_colocated_stops([west, bus_stop, east])

      assert west.categories == ["rail", "bus"]
      assert east.categories == ["rail"]
    end

    test "chains the stops no station is near, whatever they are called" do
      stops =
        for {name, lon} <- [{"High St", -0.1000}, {"The Bull", -0.0995}, {"Church", -0.0990}] do
          %Stop{name: name, lat: 51.5, lon: lon, categories: ["bus"], lines: []}
        end

      assert [%{names: nil}] = Gtfs.merge_colocated_stops(stops)
    end
  end

  defp station(name, lat, lon),
    do: %Stop{name: name, lat: lat, lon: lon, categories: ["rail"], lines: []}

  describe "Geometry.simplify/2" do
    test "keeps endpoints and drops collinear midpoints" do
      line = [[0.0, 0.0], [1.0, 0.00001], [2.0, 0.0], [3.0, 0.00001], [4.0, 0.0]]

      assert Geometry.simplify(line, 0.001) == [[0.0, 0.0], [4.0, 0.0]]
    end

    test "keeps significant deviations" do
      line = [[0.0, 0.0], [1.0, 1.0], [2.0, 0.0]]

      assert Geometry.simplify(line, 0.001) == line
    end

    test "leaves short lines untouched" do
      line = [[0.0, 0.0], [1.0, 1.0]]

      assert Geometry.simplify(line, 10.0) == line
    end
  end

  describe "Geometry.stop_to_stop?/1" do
    test "flags shapes that only join stations several kilometres apart" do
      # Berlin to Hamburg in three hops.
      assert Geometry.stop_to_stop?([[[13.37, 52.52], [12.0, 52.9], [11.0, 53.3], [10.0, 53.55]]])
    end

    test "passes shapes traced along the track" do
      traced = for i <- 0..200, do: [-0.2 + i * 0.001, 51.5 + :math.sin(i / 5) * 0.0005]

      refute Geometry.stop_to_stop?([traced])
    end

    test "passes short shuttles, which barely differ from their track" do
      refute Geometry.stop_to_stop?([[[-0.2, 51.5], [-0.17, 51.5]]])
    end
  end

  describe "Geometry.split_at_reversals/1" do
    test "splits an out-and-back hairpin at the reversal point" do
      out = [[-1.0, 51.4], [-0.99, 51.4], [-0.98, 51.4]]
      back = [[-0.98, 51.4], [-0.99, 51.4], [-1.0, 51.4]]
      hairpin = out ++ tl(back)

      assert Geometry.split_at_reversals(hairpin) == [out, back]
    end

    test "leaves ordinary curves and corners alone" do
      line = [[-1.0, 51.4], [-0.99, 51.4], [-0.99, 51.41], [-0.98, 51.42]]

      assert Geometry.split_at_reversals(line) == [line]
    end

    test "splits a hairpin whose return leg sits a platform's width aside" do
      out = for i <- 0..10, do: [-1.0 + i * 0.01, 51.4]
      back = for i <- 10..0//-1, do: [-1.0 + i * 0.01, 51.4001]

      assert [_out, _back] = Geometry.split_at_reversals(out ++ back)
    end

    test "passes short lines through" do
      assert Geometry.split_at_reversals([[-1.0, 51.4], [-0.99, 51.4]]) ==
               [[[-1.0, 51.4], [-0.99, 51.4]]]
    end

    test "tolerates duplicate consecutive points" do
      line = [[-1.0, 51.4], [-1.0, 51.4], [-0.99, 51.4]]

      assert Geometry.split_at_reversals(line) == [line]
    end
  end

  describe "Geometry.drop_redundant_lines/2" do
    # ~0.0005 degrees latitude is roughly 55 m: platform-level variance.
    test "drops strands that re-trace kept geometry" do
      main = for i <- 0..20, do: [-1.0 + i * 0.01, 51.4]
      platform_variant = for i <- 0..18, do: [-1.0 + i * 0.01, 51.4005]

      assert Geometry.drop_redundant_lines([main, platform_variant], 0.15) == [main]
    end

    test "drops exact duplicates" do
      main = for i <- 0..20, do: [-1.0 + i * 0.01, 51.4]

      assert Geometry.drop_redundant_lines([main, main], 0.15) == [main]
    end

    test "keeps genuinely diverging branches" do
      main = for i <- 0..20, do: [-1.0 + i * 0.01, 51.4]
      branch = for i <- 0..10, do: [-1.0 + i * 0.01, 51.4 + i * 0.005]

      result = Geometry.drop_redundant_lines([main, branch], 0.15)

      assert main in result
      assert branch in result
    end

    test "covers sparse straight stretches via segment sampling" do
      main = [[-1.0, 51.4], [-0.72, 51.4]]
      variant = for i <- 5..10, do: [-1.0 + i * 0.01, 51.4004]

      assert Geometry.drop_redundant_lines([main, variant], 0.15) == [main]
    end

    test "reversal split plus dedupe collapses a hairpin to one strand" do
      out = for i <- 0..10, do: [-1.0 + i * 0.01, 51.4]
      back = for i <- 10..0//-1, do: [-1.0 + i * 0.01, 51.4001]

      strands = Geometry.split_at_reversals(out ++ back)

      assert [_single] = Geometry.drop_redundant_lines(strands, 0.15)
    end
  end

  describe "Geometry.extract_network_lines/2" do
    test "draws a shared trunk once while retaining a real branch" do
      trunk = for i <- 0..20, do: [-1.0 + i * 0.01, 51.4]

      branch =
        for(i <- 0..10, do: [-1.0 + i * 0.01, 51.4004]) ++
          for(i <- 1..10, do: [-0.9, 51.4 + i * 0.005])

      assert [^trunk, unique_branch] = Geometry.extract_network_lines([trunk, branch], 0.15)
      [join_lon, join_lat] = hd(unique_branch)
      assert_in_delta join_lon, -0.9, 0.006
      assert join_lat == 51.4
      [end_lon, end_lat] = List.last(unique_branch)
      assert_in_delta end_lon, -0.9, 0.000_001
      assert_in_delta end_lat, 51.45, 0.000_001
      assert Enum.all?(tl(unique_branch), fn [lon, _lat] -> abs(lon + 0.9) < 0.001 end)
    end

    test "keeps only the novel extension of a partly overlapping path" do
      trunk = for i <- 0..20, do: [-1.0 + i * 0.01, 51.4]
      overlapping_extension = for i <- 10..25, do: [-1.0 + i * 0.01, 51.4003]

      assert [^trunk, extension] =
               Geometry.extract_network_lines([trunk, overlapping_extension], 0.15)

      [join_lon, join_lat] = hd(extension)
      assert_in_delta join_lon, -0.8, 0.01
      assert join_lat == 51.4
      assert List.last(extension) == [-0.75, 51.4003]
    end

    test "drops fully duplicated paths" do
      trunk = for i <- 0..20, do: [-1.0 + i * 0.01, 51.4]
      platform_variant = for i <- 0..20, do: [-1.0 + i * 0.01, 51.4004]

      assert Geometry.extract_network_lines([trunk, platform_variant], 0.15) == [trunk]
    end

    test "does not merge genuinely parallel tracks outside the tolerance" do
      first = for i <- 0..20, do: [-1.0 + i * 0.01, 51.4]
      second = for i <- 0..20, do: [-1.0 + i * 0.01, 51.406]

      assert Geometry.extract_network_lines([first, second], 0.15) == [first, second]
    end
  end

  describe "Geometry.remove_small_loops/1" do
    test "splices out a station-area loop where the line crosses itself" do
      # ~0.001 deg is roughly 110 m of latitude / 70 m of longitude here.
      approach = [[-1.0, 51.4], [-0.99, 51.4], [-0.98, 51.4]]
      loop = [[-0.98, 51.402], [-0.977, 51.402], [-0.977, 51.4], [-0.98, 51.4]]
      onward = [[-0.97, 51.4], [-0.96, 51.4]]

      assert Geometry.remove_small_loops(approach ++ loop ++ onward) ==
               approach ++ onward
    end

    test "leaves straight lines and gentle curves untouched" do
      line = [[-1.0, 51.4], [-0.99, 51.4], [-0.99, 51.41], [-0.98, 51.42]]

      assert Geometry.remove_small_loops(line) == line
    end

    test "keeps genuine circular routes whose loop is larger than the window" do
      circle =
        for i <- 0..12 do
          angle = i * :math.pi() / 6
          [-1.0 + 0.012 * :math.cos(angle), 51.4 + 0.008 * :math.sin(angle)]
        end

      assert Geometry.remove_small_loops(circle) == circle
    end

    test "passes short lines through" do
      line = [[-1.0, 51.4], [-0.99, 51.4]]

      assert Geometry.remove_small_loops(line) == line
    end
  end

  describe "Geometry.drop_short_shadows/3" do
    test "drops a short sliver hugging a long strand" do
      main = for i <- 0..30, do: [-1.0 + i * 0.01, 51.4]
      sliver = for i <- 0..4, do: [-0.9 + i * 0.001, 51.4008]

      assert Geometry.drop_short_shadows([main, sliver], 1.0, 0.25) == [main]
    end

    test "keeps short spurs that leave the corridor" do
      main = for i <- 0..30, do: [-1.0 + i * 0.01, 51.4]
      spur = [[-0.9, 51.4], [-0.9, 51.404], [-0.9, 51.408]]

      result = Geometry.drop_short_shadows([main, spur], 1.0, 0.25)

      assert main in result
      assert spur in result
    end

    test "leaves routes made only of short strands alone" do
      first = [[-1.0, 51.4], [-0.995, 51.4]]
      second = [[-1.0, 51.4004], [-0.995, 51.4004]]

      assert Geometry.drop_short_shadows([first, second], 1.0, 0.25) == [first, second]
    end

    test "passes single lines through" do
      line = [[-1.0, 51.4], [-0.9, 51.4]]

      assert Geometry.drop_short_shadows([line], 1.0, 0.25) == [line]
    end
  end

  describe "Geometry.round_corners/2" do
    test "replaces a sharp corner with an arc between the same endpoints" do
      corner = [[-1.0, 51.4], [-0.99, 51.4], [-0.99, 51.41]]

      rounded = Geometry.round_corners(corner, 0.15)

      assert length(rounded) > length(corner)
      assert hd(rounded) == hd(corner)
      assert List.last(rounded) == List.last(corner)
      refute [-0.99, 51.4] in rounded
    end

    test "keeps every output turn gentle enough for parallel offsets" do
      corner = [[-1.0, 51.4], [-0.99, 51.4], [-0.99, 51.41]]
      {kx, ky} = Geometry.km_scale(hd(corner))

      turns =
        corner
        |> Geometry.round_corners(0.15)
        |> Enum.map(fn [lon, lat] -> {lon * kx, lat * ky} end)
        |> Enum.chunk_every(3, 1, :discard)
        |> Enum.map(fn [{ax, ay}, {bx, by}, {cx, cy}] ->
          {ux, uy} = {bx - ax, by - ay}
          {vx, vy} = {cx - bx, cy - by}
          norm = :math.sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy))
          :math.acos(min(1.0, max(-1.0, (ux * vx + uy * vy) / norm)))
        end)

      assert Enum.max(turns) < 0.35
    end

    test "leaves straight lines and gentle bends untouched" do
      straight = [[-1.0, 51.4], [-0.99, 51.4], [-0.98, 51.4]]
      gentle = [[-1.0, 51.4], [-0.99, 51.4], [-0.98, 51.4001]]

      assert Geometry.round_corners(straight, 0.15) == straight
      assert Geometry.round_corners(gentle, 0.15) == gentle
    end

    test "leaves near-reversals for the hairpin splitter" do
      hairpin = [[-1.0, 51.4], [-0.99, 51.4], [-0.9999, 51.4001]]

      assert Geometry.round_corners(hairpin, 0.15) == hairpin
    end
  end

  describe "Geometry.stitch_lines/2" do
    test "rejoins fragments that continue one another into one strand" do
      first = [[-1.0, 51.4], [-0.99, 51.4]]
      second = [[-0.99, 51.4], [-0.98, 51.4]]
      third = [[-0.98, 51.4], [-0.97, 51.4]]

      assert Geometry.stitch_lines([first, third, second], 0.05) ==
               [[[-1.0, 51.4], [-0.99, 51.4], [-0.98, 51.4], [-0.97, 51.4]]]
    end

    test "does not stitch genuine reversal legs back into a hairpin" do
      out = [[-1.0, 51.4], [-0.99, 51.4], [-0.98, 51.4]]
      back = [[-0.98, 51.4], [-0.99, 51.4], [-1.0, 51.4]]

      assert Geometry.stitch_lines([out, back], 0.05) == [out, back]
    end

    test "leaves disconnected lines alone" do
      first = [[-1.0, 51.4], [-0.99, 51.4]]
      second = [[-0.9, 51.4], [-0.89, 51.4]]

      assert Geometry.stitch_lines([first, second], 0.05) == [first, second]
    end
  end

  describe "Geometry.split_long_segments/2" do
    test "removes implausible connector jumps while preserving valid sections" do
      line = [
        [-0.12, 51.50],
        [-0.13, 51.51],
        [-3.18, 51.48],
        [-3.19, 51.49]
      ]

      assert Geometry.split_long_segments(line, 25) == [
               [[-0.12, 51.50], [-0.13, 51.51]],
               [[-3.18, 51.48], [-3.19, 51.49]]
             ]
    end
  end
end
