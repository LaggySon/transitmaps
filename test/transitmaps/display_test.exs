defmodule Transitmaps.DisplayTest do
  use ExUnit.Case, async: true

  alias Transitmaps.Display
  alias Transitmaps.Display.Identity

  describe "Identity.lines/1" do
    test "collapses an operator's routes into one line named for the operator" do
      corridor = for i <- 0..40, do: [-1.0 + i * 0.005, 51.4]
      variant = for i <- 0..40, do: [-1.0 + i * 0.005, 51.4004]

      assert [line] =
               Identity.lines([
                 route("gw1", "Great Western Railway", [corridor], short_name: "GW1"),
                 route("gw2", "Great Western Railway", [variant], short_name: "GW2")
               ])

      assert line.name == "Great Western Railway"
      assert line.color == Identity.brand_color("Great Western Railway", "rail")
      assert length(line.geometry.coordinates) == 2
    end

    test "keeps differently coloured lines of one agency separate" do
      corridor = for i <- 0..40, do: [-1.0 + i * 0.005, 51.5]

      lines =
        Identity.lines([
          route("tfl:central", "Transport for London", [corridor],
            category: "metro",
            short_name: "Central",
            color: "#E32017"
          ),
          route("tfl:victoria", "Transport for London", [corridor],
            category: "metro",
            short_name: "Victoria",
            color: "#0098D4"
          )
        ])

      assert lines |> Enum.map(& &1.name) |> Enum.sort() == ["Central", "Victoria"]
      assert lines |> Enum.map(& &1.color) |> Enum.sort() == ["#0098D4", "#E32017"]
    end

    test "categories never merge even when agency and colour match" do
      corridor = for i <- 0..40, do: [-1.0 + i * 0.005, 51.5]

      lines =
        Identity.lines([
          route("r1", "Acme", [corridor], category: "rail", color: "#112233"),
          route("r2", "Acme", [corridor], category: "tram", color: "#112233")
        ])

      assert lines |> Enum.map(& &1.category) |> Enum.sort() == ["rail", "tram"]
    end
  end

  describe "Identity.brand_color/2" do
    test "gives corridor-sharing operators distinct colours" do
      great_western = Identity.brand_color("Great Western Railway", "rail")
      southern = Identity.brand_color("Southern", "rail")

      assert great_western =~ ~r/^#[0-9A-F]{6}$/
      assert southern =~ ~r/^#[0-9A-F]{6}$/
      refute great_western == southern
    end

    test "matches the most specific operator name first" do
      refute Identity.brand_color("Great Northern", "rail") ==
               Identity.brand_color("Northern", "rail")

      refute Identity.brand_color("South Western Railway", "rail") ==
               Identity.brand_color("Southern", "rail")
    end

    test "only applies to rail-family categories" do
      assert Identity.brand_color("Southern Vectis", "bus") == nil
      assert Identity.brand_color("Great Western Railway", "ferry") == nil
    end

    test "draws Amtrak in its brand blue rather than its feed's pale colour" do
      [line] =
        Identity.lines([
          %{
            route_id: "88",
            agency_name: "Amtrak",
            short_name: "Northeast Regional",
            long_name: nil,
            category: "intercity",
            color: "#CAE4F1",
            text_color: "#000000",
            geometry: %{type: "MultiLineString", coordinates: [[[-74.0, 40.7], [-75.2, 39.9]]]}
          }
        ])

      assert line.color == "#00539B"
      assert line.name == "Amtrak"

      # Its Thruway buses aren't rail, so they keep the feed's colour.
      assert Identity.brand_color("Amtrak", "bus") == nil
    end

    test "unknown operators keep feed colours" do
      assert Identity.brand_color("Acme Trains", "rail") == nil
      assert Identity.brand_color(nil, "rail") == nil
    end
  end

  describe "Identity.lines/1 names" do
    @track [[[-122.3, 37.8], [-122.2, 37.8]]]

    defp name_of(routes), do: routes |> Identity.lines() |> Enum.map(& &1.name)

    defp metro(id, agency, color, opts),
      do: route(id, agency, @track, [category: "metro", color: color] ++ opts)

    test "a line run as one route per direction takes its stem" do
      assert name_of([
               metro("1", nil, "#FFFF33", short_name: "Yellow-S", long_name: "Antioch to SFO"),
               metro("2", nil, "#FFFF33", short_name: "Yellow-N", long_name: "SFO to Antioch")
             ]) == ["Yellow"]
    end

    test "a line only named in full takes its long name" do
      assert name_of([
               metro("Red", "Chicago Transit Authority", "#C60C30", long_name: "Red Line")
             ]) ==
               ["Red Line"]
    end

    test "branches of one line take the line's name" do
      assert name_of([
               metro("Green-B", "MBTA", "#00843D", short_name: "B", long_name: "Green Line B"),
               metro("Green-C", "MBTA", "#00843D", short_name: "C", long_name: "Green Line C")
             ]) == ["Green Line"]
    end

    test "a few services sharing a colour list their names" do
      assert name_of([
               metro("A", "MTA", "#0062CF", short_name: "A", long_name: "8 Avenue Express"),
               metro("E", "MTA", "#0062CF", short_name: "E", long_name: "8 Avenue Local"),
               metro("C", "MTA", "#0062CF", short_name: "C", long_name: "8 Avenue Local")
             ]) == ["A C E"]
    end

    test "an operator colouring every train alike draws each line on its own" do
      routes =
        for n <- [1, 1, 2, 5],
            do: route("re#{n}", "DB Regio AG", @track, short_name: "RE#{n}", color: "#EC0016")

      assert name_of(routes) == ["RE1", "RE2", "RE5"]
    end

    test "lines riders know by colour get it when their feed has none" do
      lines =
        Identity.lines([
          route("a", "DSB S-tog", @track, short_name: "A"),
          route("b", "DSB S-tog", @track, short_name: "B"),
          route("ic", "DSB", @track, short_name: "IC")
        ])

      assert lines |> Enum.map(&{&1.name, &1.color}) |> Enum.sort() ==
               [{"A", "#0098D4"}, {"B", "#4BAF4F"}, {"DSB", "#B41730"}]
    end

    test "trains filed under number codes take their long names" do
      routes = [
        route("tgv", "SNCF VOYAGEURS", @track, short_name: "601A", long_name: "Paris - Lyon TGV"),
        route("ter", "SNCF VOYAGEURS", @track, short_name: "K5", long_name: "Toulouse - Pau"),
        route("x", "SNCF VOYAGEURS", @track, short_name: "INCONNU", long_name: "Nancy - Metz"),
        route("y", "SNCF VOYAGEURS", @track, short_name: "INCONNU", long_name: " -")
      ]

      assert name_of(routes) |> Enum.sort() ==
               ["K5", "Nancy - Metz", "Paris - Lyon TGV", "SNCF VOYAGEURS"]
    end

    test "commuter rail named only by its lines is drawn line by line" do
      routes = [
        route("cr-f", "MBTA", @track, long_name: "Fairmount Line", color: "#80276C"),
        route("cr-w", "MBTA", @track, long_name: "Framingham/Worcester Line", color: "#80276C"),
        route("cr-w2", "MBTA", @track, long_name: "Framingham/Worcester Line", color: "#80276C"),
        route("cr-fx", "MBTA", @track, long_name: "Foxboro Event Service", color: "#80276C")
      ]

      assert name_of(routes) |> Enum.sort() ==
               ["Fairmount Line", "Foxboro Event Service", "Framingham/Worcester Line"]
    end

    test "a white line takes its mode's colour, so it shows on the map" do
      [line] = Identity.lines([route("a1", "AKN", @track, short_name: "A1", color: "#FFFFFF")])
      assert line.color == "#1D4ED8"
    end

    test "yellows count as light, dark lines don't" do
      assert Identity.luminance("#FFD800") > 0.5
      assert Identity.luminance("#0062CF") < 0.5
      assert Identity.luminance(nil) == 0.0
    end

    test "unnamed routes fall back to the agency" do
      assert name_of([route("x", "Acme Rail", @track, color: "#123456")]) == ["Acme Rail"]
    end
  end

  describe "codes riders don't see" do
    test "names a letter-coded route by its long name, however long" do
      routes = [
        route("1", "NJ Transit", @track, short_name: "PASC", long_name: "Pascack Valley Line"),
        route("2", "NJ Transit", @track,
          short_name: "MNBN",
          long_name: "Main Line and Bergen County Line"
        )
      ]

      assert name_of(routes) |> Enum.sort() ==
               ["Main Line and Bergen County Line", "Pascack Valley Line"]
    end

    test "keeps a short name that is the name, or whose long name is a journey" do
      for {short, long} <- [
            {"DLR", "DLR"},
            {"EXT", "Anvers-Central -- Boom"},
            {"IC", "Intercity Line"},
            {"RER", "RER A"}
          ] do
        assert name_of([route("1", "Acme", @track, short_name: short, long_name: long)]) ==
                 [short]
      end
    end

    test "keeps the initials an agency goes by" do
      routes = [
        route("1", "Sonoma-Marin Area Rail Transit", @track,
          short_name: "SMART",
          long_name: "Main Line"
        )
      ]

      assert name_of(routes) == ["SMART"]
    end

    test "never shows a pair of station codes" do
      routes = [route("1", "Acme", @track, short_name: "GBSPX -> FRPNO", long_name: "A -> B")]
      refute "GBSPX -> FRPNO" in name_of(routes)
    end
  end

  describe "Identity.route_label/1" do
    test "calls a route by its short name, operator, long name or agency" do
      label = fn agency, short, long ->
        Identity.route_label(route("1", agency, @track, short_name: short, long_name: long))
      end

      assert label.("Great Western Railway", nil, "London - Bristol") == "Great Western Railway"
      assert label.("Deutsche Bahn", "ICE 599", nil) == "ICE 599"
      assert label.("Eurostar", "GBSPX -> FRPNO", "London -> Paris") == "Eurostar"
      assert label.("NJ Transit", "PASC", "Pascack Valley Line") == "Pascack Valley Line"
      assert label.("Acme", "K5", "Toulouse - Pau") == "K5"
      assert label.("NJ Transit", "NEC", "Northeast Corridor") == "Northeast Corridor"
      assert label.("MBTA", nil, "Fairmount Line") == "Fairmount Line"
      assert label.("MBTA", nil, "Boston - Worcester") == "MBTA"
      assert label.("SNCF", "601A", "Paris - Lyon TGV") == "SNCF"
    end
  end

  describe "a line's long name" do
    test "is left out when it says nothing more than the line or its agency" do
      for {short, long} <- [{"Central", "central"}, {"5", "Acme"}, {"5", "lijn"}] do
        assert [%{long_name: nil}] =
                 Identity.lines([
                   route("1", "Acme", @track, short_name: short, long_name: long)
                 ])
      end

      assert [%{long_name: "6 Avenue Express"}] =
               Identity.lines([
                 route("B", "MTA", @track, short_name: "B", long_name: "6 Avenue Express")
               ])
    end
  end

  describe "Identity.line_index/1" do
    test "finds a station's route in the line drawn for it" do
      routes = [
        route("gw1", "Great Western Railway", @track, short_name: "GW1", color: "#111111"),
        route("n", "MTA", @track, category: "metro", short_name: "N", color: "#FCCC0A"),
        route("q", "MTA", @track, category: "metro", short_name: "Q", color: "#FCCC0A"),
        # Two lines that share a name but not a colour.
        route("r1", "Acme", @track, category: "tram", short_name: "1", color: "#112233"),
        route("r2", "Acme", @track, category: "tram", short_name: "1", color: "#445566")
      ]

      index = Identity.line_index(routes)

      find = fn category, agency, name, color ->
        entry = %{category: category, agency: agency, name: name, color: color}
        Identity.drawn_line(index, entry)
      end

      assert find.("rail", "Great Western Railway", "GW1", "#111111") == %{
               category: "rail",
               agency: "Great Western Railway",
               name: "Great Western Railway",
               color: Identity.brand_color("Great Western Railway", "rail")
             }

      assert %{name: "N Q"} = find.("metro", "MTA", "Q", "#FCCC0A")
      assert %{color: "#445566"} = find.("tram", "Acme", "1", "#445566")

      # A route without a path is still its brand-coloured operator's.
      assert %{name: "Great Western Railway"} =
               find.("rail", "Great Western Railway", "GW9", "#111111")

      assert find.("metro", "MTA", "A", "#0039A6") == nil

      drawn =
        for line <- Identity.lines(routes),
            do: Map.take(line, [:category, :agency, :name, :color])

      assert Enum.all?(Map.values(index), &(&1 in drawn))
    end

    test "tells lines filed under one code apart by their long names" do
      routes = [
        route("e", "Transit", @track, short_name: "EXP", long_name: "Eastern Line"),
        route("w", "Transit", @track, short_name: "EXP", long_name: "Western Line")
      ]

      index = Identity.line_index(routes)

      assert [%{name: "Eastern Line"}, %{name: "Western Line"}] =
               Enum.map(routes, &Identity.drawn_line(index, Identity.station_entry(&1)))

      # A station stored with only the code could mean either.
      entry = %{Identity.station_entry(hd(routes)) | name: "EXP"}
      assert Identity.drawn_line(index, entry) == nil
    end
  end

  describe "Display.drawn_lines/1" do
    test "draws a line's parallel tracks as one, each line on its own source geometry" do
      corridor = curve(0..100, fn i -> [-1.0 + i * 0.004, 51.4] end)
      # The other direction's track, about 30 m to the side.
      other_track = Enum.map(corridor, fn [lon, lat] -> [lon, lat + 0.0003] end)

      lines =
        Display.drawn_lines([
          route("gw1", "Great Western Railway", [corridor], short_name: "GW1"),
          route("gw2", "Great Western Railway", [Enum.reverse(other_track)], short_name: "GW2"),
          route("xc1", "CrossCountry", [Enum.reverse(corridor)], short_name: "XC1")
        ])

      assert [%{name: "CrossCountry"} = cross_country, %{name: "Great Western Railway"} = gwr] =
               Enum.sort_by(lines, & &1.name)

      # Not a vertex is moved: the two operators sharing this corridor come
      # back on the very same coordinates, drawn one on top of the other, and
      # the operator's second track is left out.
      assert cross_country.geometry.coordinates == [Enum.reverse(corridor)]
      assert gwr.geometry.coordinates == [corridor]
    end

    test "keeps the track a line's branches leave its trunk by" do
      trunk = curve(0..40, fn i -> [-1.0 + i * 0.005, 51.4] end)
      branch = curve(1..20, fn i -> [-0.8 + i * 0.005, 51.416 + i * 0.005] end)

      [line] =
        Display.drawn_lines([
          route("sw1", "South Western Railway", [trunk]),
          # The return working runs the same track the other way.
          route("sw2", "South Western Railway", [Enum.reverse(trunk)]),
          # A stopping service covers half the trunk, then takes a branch.
          route("sw3", "South Western Railway", [Enum.slice(trunk, 20..40) ++ branch])
        ])

      assert [^trunk, [junction | rest]] = line.geometry.coordinates
      # The branch meets the trunk where it leaves it, and runs on its own
      # points from there.
      assert junction == List.last(trunk)
      assert rest == Enum.drop_while(branch, &(&1 not in rest))
      assert List.last(rest) == List.last(branch)
    end

    test "draws a line that runs out and back along its track once" do
      out = curve(0..40, fn i -> [-1.0 + i * 0.005, 51.4] end)

      [line] = Display.drawn_lines([route("cc1", "c2c", [out ++ tl(Enum.reverse(out))])])

      assert line.geometry.coordinates == [out]
    end
  end

  # A steady bend, so every point is a vertex the line keeps.
  defp curve(range, point) do
    Enum.map(range, fn i ->
      [lon, lat] = point.(i)
      [lon, lat + 0.00001 * i * i]
    end)
  end

  # -- helpers ----------------------------------------------------------------

  defp route(id, agency, strands, opts \\ []) do
    %{
      route_id: id,
      agency_name: agency,
      short_name: Keyword.get(opts, :short_name),
      long_name: Keyword.get(opts, :long_name),
      category: Keyword.get(opts, :category, "rail"),
      color: Keyword.get(opts, :color),
      text_color: Keyword.get(opts, :text_color),
      geometry: %{"type" => "MultiLineString", "coordinates" => strands}
    }
  end
end
