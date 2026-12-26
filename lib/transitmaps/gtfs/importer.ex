defmodule Transitmaps.Gtfs.Importer do
  @moduledoc """
  Imports a GTFS feed (zip URL or local path) into the database.

  The importer is intentionally schedule-free: it keeps only what the map
  needs — routes with a representative geometry per service pattern, and
  stations tagged with the categories of the routes that serve them.

  Lines are drawn only from the feed's `shapes.txt`. Some feeds' shapes
  merely join each route's stops with straight lines (see
  `Transitmaps.Geometry.stop_to_stop?/1`). A feed whose shapes mostly do
  that is refused: it would draw spokes across cities and countries. In a
  feed that otherwise follows the track, a straight stretch between nearby
  stations is close enough to draw, but a hop of more than 50 km isn't.

  Large files (`stop_times.txt`, `shapes.txt`) are streamed, never loaded
  wholesale. Geometries are simplified at import time so API payloads stay
  small.
  """

  require Logger

  alias Transitmaps.Departures
  alias Transitmaps.Display.Identity
  alias Transitmaps.Geometry
  alias Transitmaps.Gtfs.{Csv, RouteTypes, Timetable}
  alias Transitmaps.Repo

  @cache_dir Path.join(["priv", "gtfs_cache"])

  # Service patterns read per route, most-used first. A train line's
  # branches can each be a small share of its trips (RER C runs 81 patterns,
  # and its six most-used cover a third of its trips), so a rail route reads
  # many and keeps those that add track (see `cover_track/1`). A bus
  # route's few most-used patterns already cover its streets, and a national
  # feed runs thousands of them.
  @max_shapes_per_route 6
  @max_rail_shapes_per_route 50
  @rail_categories ~w(metro tram rail intercity)

  # A pattern is drawn when it adds this much track the route's busier
  # patterns don't already cover, in 100 m cells.
  @cover_cell_km 0.1
  @min_new_cells 3

  # ~2.5 m at UK latitudes. Keeping close-zoom geometry this precise avoids
  # long angular chords through bends while remaining compact enough to serve
  # country-wide route collections.
  @simplify_tolerance 0.000025

  @insert_batch 500

  # Routes are saved in batches of at most this many points as well: each
  # batch is unpacked from binaries into lists and JSON-encoded at once, and
  # 500 traced intercity routes (Germany's long-distance trains) came to
  # millions of points and most of a gigabyte.
  @insert_batch_points 100_000

  # What the agency list calls the hand-curated feeds. Any other feed is
  # labelled by its name unless the caller passes a label.
  @known_labels %{
    "gb-rail" => "National Rail",
    "tfl" => "Transport for London",
    "amtrak" => "Amtrak",
    "mbta-commuter" => "MBTA Commuter Rail",
    "mbta-rapid" => "MBTA Subway",
    "metro-north" => "Metro-North Railroad",
    "nyc-subway" => "NYC Subway",
    "nj-transit-rail" => "NJ Transit Rail",
    "path" => "PATH",
    "septa-regional-rail" => "SEPTA Regional Rail",
    "septa-rapid" => "SEPTA Metro",
    "marc" => "MARC Train",
    "baltimore-metro" => "Baltimore Metro SubwayLink",
    "baltimore-light-rail" => "Baltimore Light RailLink",
    "wmata-rapid" => "WMATA Metrorail",
    "tyne-wear-metro" => "Tyne and Wear Metro"
  }

  @doc """
  Imports feed `name` from `source` (a zip URL or local path), replacing any
  previous import under that name. Returns `{:error, :no_shapes}`, and
  removes any previous import, when the feed has no route shapes that
  follow the track.

  Options:

    * `:feed` — extra feed attributes to store (`country_code`,
      `subdivision`, `catalog_id`)
    * `:max_bytes` — refuse a download larger than this
    * `:keep_download` — keep the downloaded zip in the cache (default
      `true`); on-demand region imports throw theirs away
    * `:invalidate` — mark cached GeoJSON stale afterwards (default
      `true`); a region import does it once when all its feeds are in
    * `:today` — the day the stations' timetables are counted from
      (default today; see `Transitmaps.Gtfs.Timetable`)
  """
  def import_feed(name, source, opts \\ []) do
    dir = fetch_and_extract!(name, source, opts)

    try do
      routes = read_routes(dir, read_agencies(dir))
      trip_index = index_trips(dir, routes)
      shape_geometries = read_selected_shapes(dir, trip_index.selected_shape_ids)

      route_rows =
        build_route_rows(routes, trip_index, shape_geometries)
        |> normalize_feed_categories(name)
        |> Enum.map(&amtrak_as_intercity/1)
        |> name_lines(name)

      if drawable?(route_rows) do
        stations = read_stations(dir, scan_stop_times(dir, trip_index))
        timetable = Timetable.read(dir, route_rows, Keyword.take(opts, [:today]))

        persist_rows(
          name,
          source,
          route_rows,
          station_rows(stations, route_rows, timetable.timezone),
          Keyword.put(opts, :timetable, timetable)
        )
      else
        remove_feed(name)
        {:error, :no_shapes}
      end
    after
      File.rm_rf!(dir)
    end
  end

  # Great Britain's national rail, which isn't in the catalog. The copy the
  # "Shape rail feeds" workflow publishes fills in the trains its source
  # leaves unshaped (the North Wales coast); the source is the fallback.
  @gb_rail_shaped "https://github.com/LaggySon/transitmaps/releases/download/shaped-feeds/gb-rail.zip"
  @gb_rail_source "https://storage.travelwhiz.app/generated-gtfs/gb-nationalrail.gtfs.zip"

  @doc "Imports Great Britain's national rail, preferring the shaped copy."
  def import_gb_rail do
    import_feed("gb-rail", @gb_rail_shaped)
  rescue
    error ->
      Logger.warning(
        "Shaped GB rail import failed, using the source: " <> Exception.message(error)
      )

      import_feed("gb-rail", @gb_rail_source)
  end

  # The Tyne and Wear Metro, which isn't in the catalog either: the "Shape
  # rail feeds" workflow cuts it out of the Bus Open Data Service's North
  # East feed and traces it along OpenStreetMap.
  @tyne_wear_metro "https://github.com/LaggySon/transitmaps/releases/download/shaped-feeds/tyne-wear-metro.zip"

  @doc "Imports the Tyne and Wear Metro."
  def import_tyne_wear_metro, do: import_feed("tyne-wear-metro", @tyne_wear_metro)

  # A feed is drawn when shapes that follow the track outweigh shapes that
  # only join stops. Where most of its shapes are straight hops, the few
  # that pass the test are short or straight hops too (Germany's
  # long-distance feed keeps a 3 km border crossing, BreizhGo's coaches
  # hop 12 km at a time), so the whole feed is untrustworthy.
  defp drawable?(route_rows) do
    drawn_km = route_rows |> Enum.map(& &1.drawn_km) |> Enum.sum()
    stop_to_stop_km = route_rows |> Enum.map(& &1.stop_to_stop_km) |> Enum.sum()

    drawn_km > 0 and drawn_km >= stop_to_stop_km
  end

  # A feed without shapes that follow the track can only be drawn by
  # joining its stops with straight lines, which cut across cities and
  # countries, so it isn't supported. An earlier import of it goes too.
  defp remove_feed(name) do
    import Ecto.Query, only: [from: 2]

    {removed, _} = Repo.delete_all(from f in Transitmaps.Gtfs.Feed, where: f.name == ^name)
    if removed > 0, do: Transitmaps.Gtfs.GeoJsonCache.invalidate()
  end

  # Amtrak files its long-distance trains as ordinary rail, in its own feed
  # and in the regional feeds that carry some of its services.
  # Its Thruway buses stay buses: as intercity they drew no line but put
  # their bus stops on the map as train stations.
  defp amtrak_as_intercity(route) do
    if route.category == "rail" and String.contains?(route.agency_name || "", "Amtrak"),
      do: Map.put(route, :category, "intercity"),
      else: route
  end

  defp normalize_feed_categories(routes, name)
       when name in ~w(mbta-commuter septa-regional-rail) do
    Enum.filter(routes, &(&1.category == "rail"))
  end

  # PATH reports itself as conventional rail in GTFS even though it operates
  # as the New York region's high-frequency rapid-transit system.
  defp normalize_feed_categories(routes, "path") do
    Enum.map(routes, &Map.put(&1, :category, "metro"))
  end

  defp normalize_feed_categories(routes, name)
       when name in ~w(mbta-rapid nyc-subway septa-rapid baltimore-metro baltimore-light-rail) do
    Enum.filter(routes, &(&1.category in ~w(metro tram)))
  end

  defp normalize_feed_categories(routes, _name), do: routes

  # The Bus Open Data Service files the Metro's two lines under codes and
  # without colours; these are the colours Wikipedia gives the lines.
  @tyne_wear_lines %{
    "GRN" => {"Green", "Green line", "#1B873B", "#FFFFFF"},
    "YEL" => {"Yellow", "Yellow line", "#FEB300", "#000000"}
  }

  defp name_lines(routes, "tyne-wear-metro") do
    Enum.map(routes, fn route ->
      case @tyne_wear_lines[route.short_name] do
        {short, long, color, text_color} ->
          %{route | short_name: short, long_name: long, color: color, text_color: text_color}

        nil ->
          route
      end
    end)
  end

  defp name_lines(routes, _name), do: routes

  # -- download / extract ----------------------------------------------------

  defp fetch_and_extract!(name, source, opts) do
    zip_path = ensure_local_zip!(name, source)
    extract_dir = Path.join(System.tmp_dir!(), "gtfs_#{name}")

    try do
      check_size!(zip_path, opts[:max_bytes])

      File.rm_rf!(extract_dir)
      File.mkdir_p!(extract_dir)

      extract_zip!(zip_path, extract_dir)
    after
      if opts[:keep_download] == false and zip_path != source, do: File.rm(zip_path)
    end

    extract_nested_feed!(extract_dir, name)

    Logger.info("Extracted #{name} to #{extract_dir}")
    extract_dir
  end

  defp extract_zip!(zip_path, dir) do
    case :zip.extract(String.to_charlist(zip_path), cwd: String.to_charlist(dir)) do
      {:ok, _files} ->
        :ok

      # Some of MobilityData's mirrored zips (Metro Bilbao's, ACE's,
      # SamTrans's) have a web page appended after the archive, which
      # `unzip` ignores and `:zip` refuses. The archive itself is intact.
      {:error, :bad_eocd} ->
        trimmed = zip_path <> ".trimmed"

        try do
          trim_after_archive!(zip_path, trimmed)

          {:ok, _files} =
            :zip.extract(String.to_charlist(trimmed), cwd: String.to_charlist(dir))
        after
          File.rm(trimmed)
        end
    end
  end

  # Copies the archive up to the end of its end-of-central-directory record
  # (22 bytes and its comment), found in the last megabyte of the file.
  defp trim_after_archive!(zip_path, trimmed) do
    %{size: size} = File.stat!(zip_path)
    tail_size = min(size, 1_048_576)
    {:ok, file} = :file.open(zip_path, [:read, :binary, :raw])
    {:ok, tail} = :file.pread(file, size - tail_size, tail_size)
    :ok = :file.close(file)

    {at, _} = tail |> :binary.matches(<<"PK", 5, 6>>) |> List.last() || raise "not a zip"
    <<_::binary-size(at + 20), comment_length::little-16, _::binary>> = tail
    {:ok, _} = :file.copy(zip_path, trimmed, size - tail_size + at + 22 + comment_length)
  end

  defp extract_nested_feed!(dir, name) do
    if not File.exists?(Path.join(dir, "routes.txt")) do
      nested_zips = Path.wildcard(Path.join(dir, "*.zip"))

      selected =
        case name do
          "septa-regional-rail" ->
            Path.join(dir, "google_rail.zip")

          "septa-rapid" ->
            Path.join(dir, "google_bus.zip")

          _ ->
            List.first(nested_zips)
        end

      if selected && File.exists?(selected) do
        {:ok, _files} =
          :zip.extract(String.to_charlist(selected), cwd: String.to_charlist(dir))
      end
    end
  end

  defp check_size!(_zip_path, nil), do: :ok

  defp check_size!(zip_path, max_bytes) do
    %{size: size} = File.stat!(zip_path)

    if size > max_bytes do
      raise "#{Path.basename(zip_path)} is #{div(size, 1_048_576)} MB, over the import limit"
    end
  end

  defp ensure_local_zip!(name, source) do
    if String.starts_with?(source, "http") do
      File.mkdir_p!(@cache_dir)
      zip_path = Path.join(@cache_dir, "#{name}.zip")

      Logger.info("Downloading #{source}")

      request_options =
        if name == "wmata-rapid" && String.contains?(source, "api.wmata.com") do
          [headers: [{"api_key", System.fetch_env!("WMATA_API_KEY")}]]
        else
          []
        end

      %{status: 200} =
        response =
        Req.get!(source, [into: File.stream!(zip_path), raw: true] ++ request_options)

      check_complete!(zip_path, response)
      zip_path
    else
      source
    end
  end

  # A download cut short (a full disk, a dropped connection) still ends in
  # a 200, and `:zip` then fails deep in a match on the missing bytes. The
  # file is checked against the length the server sent instead.
  defp check_complete!(zip_path, response) do
    with [length] <- Req.Response.get_header(response, "content-length"),
         {expected, ""} <- Integer.parse(length),
         %{size: size} when size != expected <- File.stat!(zip_path) do
      File.rm(zip_path)
      raise "the download stopped at #{size} of #{expected} bytes"
    else
      _ -> :ok
    end
  end

  @doc """
  Removes what imports cut short by a restart leave behind: extracted feeds
  in the temporary directory and downloads in the cache. Run at boot,
  before any import starts.
  """
  def clean_leftovers do
    for dir <- Path.wildcard(Path.join(System.tmp_dir!(), "gtfs_*")), do: File.rm_rf(dir)

    for file <- Path.wildcard(Path.join(@cache_dir, "catalog-*.zip*")), do: File.rm(file)
    :ok
  end

  # -- routes & agencies -----------------------------------------------------

  defp read_agencies(dir) do
    dir
    |> Csv.stream("agency.txt")
    |> Map.new(fn row -> {row["agency_id"] || "", row["agency_name"]} end)
  end

  defp read_routes(dir, agencies) do
    dir
    |> Csv.stream("routes.txt")
    |> Map.new(fn row ->
      route_type = parse_int(row["route_type"], 3)
      route_id = :binary.copy(row["route_id"])

      {route_id,
       %{
         route_id: route_id,
         agency_name: agencies[row["agency_id"] || ""] || row["agency_id"],
         short_name: presence(row["route_short_name"]),
         long_name: presence(row["route_long_name"]),
         route_type: route_type,
         category: RouteTypes.category(route_type),
         color: normalize_color(row["route_color"]),
         text_color: normalize_color(row["route_text_color"])
       }}
    end)
  end

  # -- trips -----------------------------------------------------------------

  # One pass over trips.txt yields everything later passes need:
  #   * trip_id -> route_id (to tag stops with route categories)
  #   * the most-used shape_ids per route (its display geometry)
  #
  # A national feed runs millions of trips, so this is the import's biggest
  # table. Each trip id is copied out of the CSV line it was parsed from
  # (a parsed field otherwise keeps its whole line alive), every trip of a
  # route shares routes.txt's one copy of the route id, and trips of routes
  # the feed doesn't define are skipped: nothing could list or draw them.
  defp index_trips(dir, routes) do
    initial = %{trip_to_route: %{}, shape_counts: %{}}

    index =
      dir
      |> Csv.stream("trips.txt")
      |> Enum.reduce(initial, fn row, acc ->
        case routes[row["route_id"]] do
          nil ->
            acc

          %{route_id: route_id} ->
            acc = put_in(acc.trip_to_route[:binary.copy(row["trip_id"])], route_id)

            case presence(row["shape_id"]) do
              nil -> acc
              shape_id -> update_in(acc.shape_counts[route_id], &increment_count(&1, shape_id))
            end
        end
      end)

    selected = select_shapes_per_route(index.shape_counts, routes)

    %{
      trip_to_route: index.trip_to_route,
      route_shape_ids: selected,
      selected_shape_ids: selected |> Map.values() |> List.flatten() |> MapSet.new()
    }
  end

  defp increment_count(nil, shape_id), do: %{:binary.copy(shape_id) => 1}

  defp increment_count(counts, shape_id) do
    case counts do
      %{^shape_id => count} -> %{counts | shape_id => count + 1}
      _ -> Map.put(counts, :binary.copy(shape_id), 1)
    end
  end

  defp select_shapes_per_route(shape_counts, routes) do
    Map.new(shape_counts, fn {route_id, counts} ->
      limit =
        if routes[route_id].category in @rail_categories,
          do: @max_rail_shapes_per_route,
          else: @max_shapes_per_route

      top_shapes =
        counts
        |> Enum.sort_by(fn {_shape_id, count} -> -count end)
        |> Enum.take(limit)
        |> Enum.map(fn {shape_id, _count} -> shape_id end)

      {route_id, top_shapes}
    end)
  end

  # -- shapes ------------------------------------------------------------------

  # shapes.txt holds every point of every shape (tens of millions of rows in
  # a national feed), so each wanted shape is simplified as soon as its rows
  # end and only the simplified line is kept. Feeds list a shape's rows
  # together, but GTFS doesn't promise it: a shape whose rows turn up again
  # after another wanted shape's is set aside and read whole in a second
  # pass, so its line comes out the same either way.
  #
  # Each shape comes back as `%{line: line, track: lines, hop_km: km}`:
  # the whole simplified line, and the pieces of it that follow the track.
  # Some feeds trace their own network but join stations abroad (NS
  # International, DSB, GoVolta, Snälltåget) with straight hops of up to
  # hundreds of kilometres. In the raw shape such a hop is one gap from one
  # station to the next, which traced track never is, however sparse its
  # points (Amtrak's run 80 km apart, but never between two stations). Hops
  # of more than 50 km are cut out and their length kept in `hop_km`;
  # shorter ones, like a regional line's run outside its own network
  # (typically 5–20 km between stations), stay drawn, since a gap would look
  # worse than a straight stretch. So is any gap of more than 100 km, which
  # no traced track has and broken shapes do (NS's Amsterdam–Hannover ICE
  # jumps 185 km from Osnabrück).
  #
  # The reading runs in its own short-lived process, so the garbage of
  # parsing gigabytes of rows goes with it, and each line it keeps is packed
  # (see `pack_line/1`), so passing them back copies nothing. A file that
  # can't be read raises here, in the caller, as it would without the task,
  # so the import is marked failed rather than taking its worker down.
  @doc false
  def read_selected_shapes(dir, selected_shape_ids) do
    fn ->
      try do
        stops = read_stop_grid(dir)
        {lines, scattered} = read_grouped_shapes(dir, selected_shape_ids, stops)

        if MapSet.size(scattered) == 0,
          do: {:ok, lines},
          else: {:ok, Map.merge(lines, read_whole_shapes(dir, scattered, stops))}
      rescue
        error -> {:error, error, __STACKTRACE__}
      end
    end
    |> Task.async()
    |> Task.await(:infinity)
    |> case do
      {:ok, lines} -> lines
      {:error, error, stacktrace} -> reraise error, stacktrace
    end
  end

  defp read_grouped_shapes(dir, selected_shape_ids, stops) do
    {lines, scattered, current} =
      dir
      |> Csv.stream("shapes.txt")
      |> Stream.filter(&MapSet.member?(selected_shape_ids, &1["shape_id"]))
      |> Enum.reduce({%{}, MapSet.new(), nil}, fn row, {lines, scattered, current} ->
        shape_id = row["shape_id"]

        case current do
          {^shape_id, points} ->
            {lines, scattered, {shape_id, [shape_point(row) | points]}}

          _ ->
            {lines, scattered} = finish_shape(current, lines, scattered, stops)
            {lines, scattered, {:binary.copy(shape_id), [shape_point(row)]}}
        end
      end)

    finish_shape(current, lines, scattered, stops)
  end

  defp finish_shape(nil, lines, scattered, _stops), do: {lines, scattered}

  defp finish_shape({shape_id, points}, lines, scattered, stops) do
    if Map.has_key?(lines, shape_id) or MapSet.member?(scattered, shape_id),
      do: {Map.delete(lines, shape_id), MapSet.put(scattered, shape_id)},
      else: {Map.put(lines, shape_id, simplified_shape(points, stops)), scattered}
  end

  defp read_whole_shapes(dir, shape_ids, stops) do
    dir
    |> Csv.stream("shapes.txt")
    |> Stream.filter(&MapSet.member?(shape_ids, &1["shape_id"]))
    |> Enum.reduce(%{}, fn row, acc ->
      shape_id = row["shape_id"]
      point = shape_point(row)

      if is_map_key(acc, shape_id),
        do: Map.update!(acc, shape_id, &[point | &1]),
        else: Map.put(acc, :binary.copy(shape_id), [point])
    end)
    |> Map.new(fn {shape_id, points} -> {shape_id, simplified_shape(points, stops)} end)
  end

  defp shape_point(row) do
    {parse_int(row["shape_pt_sequence"], 0), parse_float(row["shape_pt_lon"]),
     parse_float(row["shape_pt_lat"])}
  end

  defp simplified_shape(points, stops) do
    line = points |> Enum.sort() |> Enum.map(fn {_seq, lon, lat} -> [lon, lat] end)
    whole = simplify_line(line)
    {pieces, hop_km} = cut_station_hops(line, stops)

    case pieces do
      [^line] -> %{line: whole, track: [whole], hop_km: 0.0}
      pieces -> %{line: whole, track: Enum.map(pieces, &simplify_line/1), hop_km: hop_km}
    end
  end

  defp simplify_line(line), do: line |> Geometry.simplify(@simplify_tolerance) |> pack_line()

  @hop_km 50.0
  @station_radius_km 0.15
  @max_gap_km 100.0

  defp cut_station_hops([first | rest], stops) when map_size(stops) > 0 do
    {pieces, current, hop_km, _previous} =
      Enum.reduce(rest, {[], [first], 0.0, first}, fn point,
                                                      {pieces, current, hop_km, previous} ->
        if station_hop?(previous, point, stops) do
          {[Enum.reverse(current) | pieces], [point], hop_km + haversine(previous, point), point}
        else
          {pieces, [point | current], hop_km, point}
        end
      end)

    pieces =
      [Enum.reverse(current) | pieces] |> Enum.reverse() |> Enum.filter(&match?([_, _ | _], &1))

    {pieces, hop_km}
  end

  defp cut_station_hops(line, _stops), do: {[line], 0.0}

  defp station_hop?(from, to, stops) do
    gap = haversine(from, to)

    gap > @max_gap_km or
      (gap > @hop_km and near_stop?(from, stops) and near_stop?(to, stops))
  end

  defp haversine(from, to), do: Geometry.length_km([[from, to]])

  # Stops by ~1 km grid cell, so a point's neighbours are in its own cell
  # and the eight around it.
  defp read_stop_grid(dir) do
    dir
    |> Csv.stream("stops.txt")
    |> Enum.reduce(%{}, fn row, grid ->
      case {parse_float(row["stop_lon"]), parse_float(row["stop_lat"])} do
        {lon, lat} when is_float(lon) and is_float(lat) ->
          Map.update(grid, stop_cell([lon, lat]), [[lon, lat]], &[[lon, lat] | &1])

        _ ->
          grid
      end
    end)
  end

  defp stop_cell([lon, lat]), do: {floor(lon * 100), floor(lat * 100)}

  defp near_stop?([lon, lat] = point, stops) when is_float(lon) and is_float(lat) do
    {x, y} = stop_cell(point)

    Enum.any?(for(dx <- -1..1, dy <- -1..1, do: {x + dx, y + dy}), fn cell ->
      stops |> Map.get(cell, []) |> Enum.any?(&(haversine(point, &1) < @station_radius_km))
    end)
  end

  defp near_stop?(_point, _stops), do: false

  # A national feed keeps millions of simplified points until they're saved.
  # As `[lon, lat]` lists they take about 80 bytes each; packed as two
  # 64-bit floats, 16, and a float comes back out exactly as it went in. A
  # line with a coordinate that didn't parse stays a list, as it always was.
  defp pack_line(line) do
    if Enum.all?(line, fn [lon, lat] -> is_float(lon) and is_float(lat) end),
      do: for([lon, lat] <- line, into: <<>>, do: <<lon::float-64, lat::float-64>>),
      else: line
  end

  @doc false
  def unpack_line(packed) when is_binary(packed),
    do: for(<<lon::float-64, lat::float-64 <- packed>>, do: [lon, lat])

  def unpack_line(line) when is_list(line), do: line

  defp line_length(packed) when is_binary(packed), do: div(byte_size(packed), 16)
  defp line_length(line) when is_list(line), do: length(line)

  # -- stop_times ---------------------------------------------------------------

  # One streaming pass over the (potentially huge) stop_times.txt collects
  # stop_id -> the routes serving it. A stop is called at by the same route
  # over and over, so the set is only rebuilt for a route it hasn't seen.
  defp scan_stop_times(dir, trip_index) do
    dir
    |> Csv.stream("stop_times.txt")
    |> Enum.reduce(%{}, fn row, stop_route_ids ->
      stop_id = row["stop_id"]

      case {trip_index.trip_to_route[row["trip_id"]], stop_route_ids} do
        {nil, _} ->
          stop_route_ids

        {route_id, %{^stop_id => route_ids}} ->
          if MapSet.member?(route_ids, route_id),
            do: stop_route_ids,
            else: %{stop_route_ids | stop_id => MapSet.put(route_ids, route_id)}

        {route_id, _} ->
          Map.put(stop_route_ids, :binary.copy(stop_id), MapSet.new([route_id]))
      end
    end)
  end

  # -- stops --------------------------------------------------------------------

  # Categories roll up from platforms to their parent station so the map
  # shows one marker per station, the way Apple Maps does.
  defp read_stations(dir, stop_route_ids) do
    all_stops =
      dir
      |> Csv.stream("stops.txt")
      |> Map.new(fn row ->
        stop_id = :binary.copy(row["stop_id"])

        {stop_id,
         %{
           stop_id: stop_id,
           name: copy_presence(row["stop_name"]),
           lat: parse_float(row["stop_lat"]),
           lon: parse_float(row["stop_lon"]),
           location_type: parse_int(row["location_type"], 0),
           parent_station: copy_presence(row["parent_station"]),
           timezone: copy_presence(row["stop_timezone"])
         }}
      end)

    # A platform's zone, for stations that don't give their own.
    platform_zones =
      all_stops
      |> Map.values()
      |> Enum.filter(&(&1.parent_station && &1.timezone))
      |> Enum.sort_by(& &1.stop_id, :desc)
      |> Map.new(&{&1.parent_station, &1.timezone})

    stop_route_ids
    |> Enum.reduce(%{}, fn {stop_id, route_ids}, station_routes ->
      case station_for(all_stops, stop_id) do
        nil ->
          station_routes

        station_id ->
          Map.update(station_routes, station_id, route_ids, &MapSet.union(&1, route_ids))
      end
    end)
    |> Map.new(fn {station_id, route_ids} ->
      station = all_stops[station_id]
      parent = all_stops[station.parent_station]

      timezone =
        station.timezone || (parent && parent.timezone) || platform_zones[station_id]

      {station_id, Map.merge(station, %{route_ids: route_ids, timezone: timezone})}
    end)
  end

  defp station_for(all_stops, stop_id) do
    case all_stops[stop_id] do
      nil -> nil
      %{parent_station: nil} -> stop_id
      %{parent_station: parent} -> if Map.has_key?(all_stops, parent), do: parent, else: stop_id
    end
  end

  # -- assembling rows ------------------------------------------------------------

  # Every route that runs is kept, so its stations list it, and every route
  # with a shape is drawn.
  defp build_route_rows(routes, trip_index, shape_geometries) do
    running = trip_index.trip_to_route |> Map.values() |> MapSet.new()

    routes
    |> Map.values()
    |> Enum.map(fn route ->
      Map.merge(route, shape_multiline(route, trip_index.route_shape_ids, shape_geometries))
    end)
    |> Enum.filter(&(&1.geometry || MapSet.member?(running, &1.route_id)))
  end

  # The route's drawn geometry (nil when it has no shape), and for judging
  # the feed, how much of it follows the track and how much only joins
  # stops, counting hops cut out. A route that only joins its stops is still
  # drawn — its stations are a few kilometres apart at most, once long hops
  # are cut — but a feed made of them is refused. Ferries and cable cars
  # really do run straight between their stops, so they keep their whole
  # shapes.
  defp shape_multiline(route, route_shape_ids, shape_geometries) do
    shapes =
      route_shape_ids
      |> Map.get(route.route_id, [])
      |> Enum.map(&shape_geometries[&1])
      |> Enum.reject(&is_nil/1)

    {packed, hop_km} =
      if route.category in ~w(ferry other),
        do: {Enum.map(shapes, & &1.line), 0.0},
        else: {Enum.flat_map(shapes, & &1.track), shapes |> Enum.map(& &1.hop_km) |> Enum.sum()}

    %{lines: packed, length_km: length_km, segments: segments} =
      packed
      |> Enum.reject(&(line_length(&1) < 2))
      |> cover_track()

    cond do
      packed == [] ->
        %{geometry: nil, drawn_km: 0.0, stop_to_stop_km: hop_km}

      route.category not in ~w(ferry other) and
          Geometry.stop_to_stop_length?(length_km, segments) ->
        %{
          geometry: %{type: "MultiLineString", coordinates: packed},
          drawn_km: 0.0,
          stop_to_stop_km: hop_km + length_km
        }

      true ->
        %{
          geometry: %{type: "MultiLineString", coordinates: packed},
          drawn_km: length_km,
          stop_to_stop_km: hop_km
        }
    end
  end

  # Keeps each packed line (most-used first) that adds track the kept ones
  # don't cover: a branch, not the same track run in the other direction or
  # with one more stop. Lines are unpacked one at a time and kept as they
  # were packed, so a route with dozens of long traced patterns
  # (Switzerland's) never holds them all as lists at once. Also measures
  # what is kept.
  defp cover_track(packed) do
    initial = %{lines: [], covered: MapSet.new(), scale: nil, length_km: 0.0, segments: 0}

    packed
    |> Enum.reduce(initial, fn packed_line, acc ->
      line = unpack_line(packed_line)
      scale = acc.scale || Geometry.km_scale(hd(line))
      cells = Geometry.covered_cells(line, scale, @cover_cell_km)

      if acc.lines == [] or MapSet.size(MapSet.difference(cells, acc.covered)) >= @min_new_cells do
        %{
          acc
          | lines: [packed_line | acc.lines],
            covered: MapSet.union(acc.covered, cells),
            scale: scale,
            length_km: acc.length_km + Geometry.length_km([line]),
            segments: acc.segments + length(line) - 1
        }
      else
        acc
      end
    end)
    |> Map.update!(:lines, &Enum.reverse/1)
  end

  defp station_rows(stations, route_rows, feed_zone) do
    retained_route_ids = MapSet.new(route_rows, & &1.route_id)

    stations
    |> Map.values()
    |> Enum.filter(&(&1.lat && &1.lon))
    |> Enum.map(
      &Map.take(&1, [:stop_id, :name, :lat, :lon, :location_type, :route_ids, :timezone])
    )
    |> Enum.map(&Map.update!(&1, :timezone, fn zone -> other_zone(zone, feed_zone) end))
    |> Enum.map(fn station ->
      Map.update!(
        station,
        :route_ids,
        &Enum.filter(&1, fn id -> MapSet.member?(retained_route_ids, id) end)
      )
    end)
    |> Enum.reject(&Enum.empty?(&1.route_ids))
  end

  # A station's zone is kept only where it says something: a real zone that
  # isn't the feed's own.
  defp other_zone(nil, _feed_zone), do: nil

  defp other_zone(zone, feed_zone) do
    if Departures.valid_timezone(zone) == zone and zone != (feed_zone || "Etc/UTC"), do: zone
  end

  # -- persistence -------------------------------------------------------------

  # `opts[:timetable]` is the feed's `Transitmaps.Gtfs.Timetable`, if it has
  # one; a feed imported without (TfL's) can still name its time zone in
  # `opts[:feed]`.
  @doc false
  def persist_rows(name, source, route_rows, station_rows, opts \\ []) do
    now = DateTime.utc_now(:second)

    routes_by_id = Map.new(route_rows, fn route -> {route.route_id, route} end)
    timetable = Keyword.get(opts, :timetable)

    result =
      Repo.transaction(
        fn ->
          attrs =
            opts
            |> Keyword.get(:feed, %{})
            |> Map.merge(service_area(station_rows, route_rows))
            |> Map.merge(timetable_attrs(timetable))

          feed = upsert_feed!(name, source, now, attrs)

          Repo.delete_all(feed_scope(Transitmaps.Gtfs.Route, feed.id))
          Repo.delete_all(feed_scope(Transitmaps.Gtfs.Stop, feed.id))
          Repo.delete_all(feed_scope("trip_calls", feed.id))
          insert_trip_calls!(feed.id, timetable)

          route_rows
          |> batches_by_points()
          |> Enum.each(fn batch ->
            Repo.insert_all(
              Transitmaps.Gtfs.Route,
              Enum.map(batch, &route_insert(&1, feed.id, now))
            )
          end)

          station_rows
          |> Stream.map(&stop_insert(&1, feed.id, now, routes_by_id))
          |> Stream.chunk_every(@insert_batch)
          |> Enum.each(fn batch ->
            {_count, inserted} =
              Repo.insert_all(Transitmaps.Gtfs.Stop, batch, returning: [:id, :stop_id])

            insert_departures!(inserted, timetable)
          end)

          Logger.info(
            "Imported #{length(route_rows)} routes, #{length(station_rows)} stops for feed #{name}"
          )

          feed
        end,
        timeout: :infinity
      )

    if Keyword.get(opts, :invalidate, true), do: Transitmaps.Gtfs.GeoJsonCache.invalidate()
    result
  end

  defp timetable_attrs(nil), do: %{}

  defp timetable_attrs(timetable) do
    %{
      timezone: timetable.timezone,
      timetable_from: timetable.from,
      trip_buckets: timetable[:trips] && timetable.trips.count
    }
  end

  # A bucket of a national feed's trips runs to tens of kilobytes.
  defp insert_trip_calls!(_feed_id, nil), do: :ok
  defp insert_trip_calls!(_feed_id, %{trips: nil}), do: :ok

  defp insert_trip_calls!(feed_id, %{trips: %{buckets: buckets}}) do
    buckets
    |> Enum.map(fn {bucket, calls} -> %{feed_id: feed_id, bucket: bucket, calls: calls} end)
    |> Enum.chunk_every(100)
    |> Enum.each(&Repo.insert_all("trip_calls", &1))
  end

  # A big station's departures run to a few hundred kilobytes, so they go
  # in small batches.
  defp insert_departures!(_inserted, nil), do: :ok

  defp insert_departures!(inserted, %{stations: stations}) do
    inserted
    |> Enum.flat_map(fn %{id: id, stop_id: stop_id} ->
      case stations do
        %{^stop_id => departures} -> [%{stop_id: id, departures: departures}]
        _ -> []
      end
    end)
    |> Enum.chunk_every(50)
    |> Enum.each(&Repo.insert_all("stop_departures", &1))
  end

  defp feed_scope(schema, feed_id) do
    import Ecto.Query, only: [from: 2]
    from(r in schema, where: r.feed_id == ^feed_id)
  end

  # The box the map tests against what is on screen: the feed is loaded
  # whenever the view overlaps it. It covers the stops' 1st–99th percentile
  # box (percentiles, so one stop geocoded to 0,0 can't stretch the feed
  # over half the planet) and every line drawn, so a line running far from
  # the feed's centre (NS International's trains to Berlin) still loads
  # when the view is on its far end.
  defp service_area(stations, route_rows) do
    [stations_box(stations), lines_box(route_rows)]
    |> Enum.reject(&(&1 == %{}))
    |> Enum.reduce(%{}, fn
      box, acc when acc == %{} ->
        box

      box, acc ->
        %{
          min_lon: min(acc.min_lon, box.min_lon),
          min_lat: min(acc.min_lat, box.min_lat),
          max_lon: max(acc.max_lon, box.max_lon),
          max_lat: max(acc.max_lat, box.max_lat)
        }
    end)
  end

  # Points at 0,0 are junk, not Null Island.
  defp lines_box(route_rows) do
    route_rows
    |> Enum.flat_map(fn
      %{geometry: %{coordinates: lines}} -> lines
      # TfL's come as they are stored.
      %{geometry: %{"coordinates" => lines}} -> lines
      _route -> []
    end)
    |> Enum.reduce(%{}, fn packed, box ->
      packed
      |> unpack_line()
      |> Enum.reject(fn [lon, lat] -> abs(lon) < 1 and abs(lat) < 1 end)
      |> Enum.reduce(box, fn [lon, lat], box ->
        if box == %{},
          do: %{min_lon: lon, min_lat: lat, max_lon: lon, max_lat: lat},
          else: %{
            min_lon: min(box.min_lon, lon),
            min_lat: min(box.min_lat, lat),
            max_lon: max(box.max_lon, lon),
            max_lat: max(box.max_lat, lat)
          }
      end)
    end)
  end

  defp stations_box([]), do: %{}

  defp stations_box(stations) do
    lons = stations |> Enum.map(& &1.lon) |> Enum.sort() |> List.to_tuple()
    lats = stations |> Enum.map(& &1.lat) |> Enum.sort() |> List.to_tuple()
    low = div(tuple_size(lons), 100)
    high = tuple_size(lons) - 1 - low

    %{
      min_lon: elem(lons, low),
      min_lat: elem(lats, low),
      max_lon: elem(lons, high),
      max_lat: elem(lats, high)
    }
  end

  defp upsert_feed!(name, source, now, attrs) do
    attrs =
      %{label: Map.get(@known_labels, name, name)}
      |> Map.merge(
        Map.take(attrs, [
          :label,
          :catalog_id,
          :min_lon,
          :min_lat,
          :max_lon,
          :max_lat,
          :timezone,
          :timetable_from,
          :trip_buckets
        ])
      )

    Repo.insert!(
      struct(
        %Transitmaps.Gtfs.Feed{
          name: name,
          url: source,
          imported_at: now,
          inserted_at: now,
          updated_at: now
        },
        attrs
      ),
      on_conflict: [set: [url: source, imported_at: now, updated_at: now] ++ Map.to_list(attrs)],
      conflict_target: :name,
      returning: true
    )
  end

  defp route_insert(route, feed_id, now) do
    route
    |> Map.take([
      :route_id,
      :agency_name,
      :short_name,
      :long_name,
      :route_type,
      :category,
      :color,
      :text_color,
      :geometry
    ])
    |> Map.merge(%{feed_id: feed_id, inserted_at: now, updated_at: now})
    |> Map.replace_lazy(:geometry, &unpack_geometry/1)
  end

  defp unpack_geometry(%{coordinates: lines} = geometry),
    do: %{geometry | coordinates: Enum.map(lines, &unpack_line/1)}

  defp unpack_geometry(geometry), do: geometry

  defp stop_insert(station, feed_id, now, routes_by_id) do
    lines =
      station.route_ids
      |> Enum.map(&routes_by_id[&1])
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&Identity.station_entry/1)
      # A train and its replacement bus can share all but the category.
      |> Enum.uniq()
      |> Enum.sort_by(&{&1.category, &1.name})

    categories =
      lines
      |> Enum.map(& &1.category)
      |> Enum.uniq()
      |> Enum.sort()

    station
    |> Map.take([:stop_id, :name, :lat, :lon, :location_type])
    |> Map.merge(%{
      feed_id: feed_id,
      timezone: station[:timezone],
      categories: categories,
      lines: lines,
      inserted_at: now,
      updated_at: now
    })
  end

  # Rows may be a stream, so a batch is only built just before it's inserted.
  defp batches_by_points(route_rows) do
    Stream.chunk_while(
      route_rows,
      {[], 0, 0},
      fn route, {batch, count, points} ->
        route_points = geometry_points(route.geometry)

        if batch != [] and
             (count >= @insert_batch or points + route_points > @insert_batch_points),
           do: {:cont, Enum.reverse(batch), {[route], 1, route_points}},
           else: {:cont, {[route | batch], count + 1, points + route_points}}
      end,
      fn
        {[], _count, _points} -> {:cont, {[], 0, 0}}
        {batch, _count, _points} -> {:cont, Enum.reverse(batch), {[], 0, 0}}
      end
    )
  end

  defp geometry_points(%{coordinates: lines}), do: lines |> Enum.map(&line_length/1) |> Enum.sum()
  defp geometry_points(_geometry), do: 0

  # -- parsing helpers -----------------------------------------------------------

  defp presence(nil), do: nil
  defp presence(""), do: nil
  defp presence(value), do: value

  # For values kept past their CSV line, which would otherwise stay alive.
  defp copy_presence(value) do
    if value = presence(value), do: :binary.copy(value)
  end

  defp parse_int(nil, default), do: default
  defp parse_int("", default), do: default

  defp parse_int(value, default) do
    case Integer.parse(value) do
      {int, _rest} -> int
      :error -> default
    end
  end

  defp parse_float(nil), do: nil
  defp parse_float(""), do: nil

  defp parse_float(value) do
    case Float.parse(value) do
      {float, _rest} -> float
      :error -> nil
    end
  end

  defp normalize_color(nil), do: nil
  defp normalize_color(""), do: nil
  defp normalize_color("#" <> hex), do: normalize_color(hex)
  defp normalize_color(hex) when byte_size(hex) == 6, do: "#" <> String.upcase(hex)
  defp normalize_color(_), do: nil
end
