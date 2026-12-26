defmodule Transitmaps.Gtfs do
  @moduledoc """
  Query context for imported GTFS data, serving map-ready GeoJSON.

  Route display work — which lines exist and what each is called — lives
  in `Transitmaps.Display`; this module queries the database and shapes
  the results into GeoJSON.
  """

  import Ecto.Query

  alias Transitmaps.Display
  alias Transitmaps.Display.Identity
  alias Transitmaps.Geometry
  alias Transitmaps.Gtfs.{Feed, Route, RouteTypes, Stop}
  alias Transitmaps.Repo
  alias Transitmaps.StationNames

  @doc """
  Parses a comma-separated category list (`"rail,metro"`), keeping only
  known categories. Unknown or empty input yields `[]`.
  """
  def sanitize_categories(param) when is_binary(param) do
    param
    |> String.split(",", trim: true)
    |> Enum.filter(&(&1 in RouteTypes.categories()))
    |> Enum.uniq()
  end

  def sanitize_categories(_), do: []

  @doc """
  Parses the `detail` a map asks its lines in: `"low"` or `"mid"` for a
  zoomed-out map, anything else for full detail.
  """
  def sanitize_detail("low"), do: :low
  def sanitize_detail("mid"), do: :mid
  def sanitize_detail(_), do: :full

  # A zoomed-out map can't show a national network's every curve, and a phone
  # runs out of memory holding them: a view of Belgium at country zoom spans
  # forty agencies and well over 100 MB of full-detail track. Below zoom 8
  # (`:low`) and 11 (`:mid`) the lines are simplified to under half a pixel
  # at the band's closest zoom, and their coordinates rounded to match.
  # Tolerances are in degrees; zoom bands are in transit_map.js.
  @detail %{low: {0.0015, 4}, mid: {0.0002, 5}}

  @doc """
  Feed `feed_id`'s drawn lines in `categories`, as GeoJSON, at `detail`
  (see `sanitize_detail/1`).
  """
  def route_feature_collection(categories, feed_id, detail \\ :full) do
    Route
    |> where([r], r.feed_id == ^feed_id)
    |> where([r], r.category in ^categories)
    |> where([r], not is_nil(r.geometry))
    # A national network's lines are tens of megabytes; this builds a cached
    # response, so it may take longer than a request's usual 15 seconds.
    |> Repo.all(timeout: :timer.minutes(1))
    |> Display.drawn_lines()
    |> Enum.map(&line_feature(&1, feed_id, detail))
    |> feature_collection()
  end

  @doc """
  Feed `feed_id`'s stations serving `categories`, as GeoJSON. Clustering
  sees every stop in the feed, not just the requested categories, so a rail
  station still lists the buses calling outside it. Stations of different
  agencies are merged by the map, which is what knows which agencies are
  on screen together.
  """
  def stop_feature_collection(categories, feed_id) do
    feed_name = Repo.one(from f in Feed, where: f.id == ^feed_id, select: f.name)
    line_index = feed_line_index(feed_id)

    Stop
    |> where([s], s.feed_id == ^feed_id)
    |> Repo.all(timeout: :timer.minutes(1))
    |> without_replacement_buses(feed_name)
    |> with_departure_ids(feed_id, feed_name)
    |> merge_colocated_stops()
    |> Enum.filter(fn stop -> Enum.any?(stop.categories, &(&1 in categories)) end)
    |> Enum.map(&stop_feature(&1, line_index))
    |> feature_collection()
  end

  # Which drawn line each of the feed's routes is part of. The geometry is
  # megabytes and says nothing about that, so it stays in the database.
  defp feed_line_index(feed_id) do
    Route
    |> where([r], r.feed_id == ^feed_id)
    |> where([r], not is_nil(r.geometry))
    |> select(
      [r],
      map(r, [:route_id, :agency_name, :short_name, :long_name, :category, :color])
    )
    |> Repo.all(timeout: :timer.minutes(1))
    |> Identity.line_index()
  end

  # The hand-curated National Rail feed files rail-replacement buses as bus
  # routes with no geometry. They are never drawn, so stations don't list
  # them, and a stop that serves nothing else is left out.
  defp without_replacement_buses(stops, "gb-rail") do
    Enum.flat_map(stops, fn stop ->
      case Enum.split_with(stop.lines, &(line_value(&1, :category) == "bus")) do
        {[], _lines} -> [stop]
        {_buses, []} -> []
        {_buses, lines} -> [%{stop | lines: lines, categories: stop.categories -- ["bus"]}]
      end
    end)
  end

  defp without_replacement_buses(stops, _feed_name), do: stops

  # Which stops have departures to show: those with a timetable, and every
  # TfL station, whose departures come live from TfL.
  defp with_departure_ids(stops, feed_id, feed_name) do
    live_only? = feed_name == "tfl"

    timetabled =
      if live_only? do
        MapSet.new()
      else
        from(d in "stop_departures",
          join: s in Stop,
          on: s.id == d.stop_id,
          where: s.feed_id == ^feed_id,
          select: d.stop_id
        )
        |> Repo.all(timeout: :timer.minutes(1))
        |> MapSet.new()
      end

    Enum.map(stops, fn stop ->
      if live_only? or MapSet.member?(timetabled, stop.id),
        do: %{stop | departure_ids: [stop.id]},
        else: stop
    end)
  end

  # How far apart two stops can be and still be one place. A big interchange
  # spreads its entrances over a couple of hundred metres, so stations reach
  # that far when their names say they are one: distance alone would take
  # Times Square into Bryant Park. Stations whose names only overlap ("Grand
  # Central-42 St", "Grand Central") join when they are all but on top of
  # one another. Bus stops and piers join only from close by, or a high
  # street's worth of them would become one marker.
  @station_merge_km 0.25
  @covered_merge_km 0.08
  @stop_merge_km 0.05

  @station_categories ~w(rail metro intercity tram)

  @doc false
  def merge_colocated_stops(stops) do
    {stations, others} = Enum.split_with(stops, &station?/1)
    groups = group_stations(stations)
    {attached, apart} = attach_to_stations(others, groups)

    with_stations =
      for {group, index} <- Enum.with_index(groups) do
        members = Enum.map(group, &elem(&1, 0)) ++ Map.get(attached, index, [])
        members |> merge_stops() |> name_station(group)
      end

    without_stations =
      apart
      |> cluster_colocated(@stop_merge_km, & &1, &within?(&1, &2, @stop_merge_km))
      |> Enum.map(&%{merge_stops(&1) | name: preferred_station_name(&1)})

    with_stations ++ without_stations
  end

  # Groups of `{stop, name key}`, each name's words worked out once.
  @doc false
  def group_stations(stations) do
    stations
    |> Enum.map(&{&1, StationNames.key(&1.name)})
    |> cluster_colocated(@station_merge_km, &elem(&1, 0), &one_station?/2)
  end

  defp one_station?({one, one_key}, {other, other_key}) do
    (within?(one, other, @station_merge_km) and StationNames.same?(one_key, other_key)) or
      (within?(one, other, @covered_merge_km) and
         (StationNames.covers?(one_key, other_key) or StationNames.covers?(other_key, one_key)))
  end

  # A rail station still lists the buses calling outside it: each other stop
  # near a station joins the nearest one, and never links two of them.
  # Returns the stops joined, by group number, and the stops left over.
  defp attach_to_stations(others, groups) do
    stations =
      for {group, index} <- Enum.with_index(groups), {stop, _key} <- group, do: {stop, index}

    cells = Enum.group_by(stations, fn {stop, _index} -> cell(stop, @stop_merge_km) end)

    {attached, apart} =
      Enum.reduce(others, {%{}, []}, fn stop, {attached, apart} ->
        stop
        |> neighbours(cells, @stop_merge_km)
        |> Enum.filter(fn {station, _index} -> within?(stop, station, @stop_merge_km) end)
        |> case do
          [] ->
            {attached, [stop | apart]}

          near ->
            {_station, index} =
              Enum.min_by(near, fn {station, _index} -> distance_km(stop, station) end)

            {Map.update(attached, index, [stop], &[stop | &1]), apart}
        end
      end)

    {attached, Enum.reverse(apart)}
  end

  # Items chain into a cluster while each hop passes `joins?`, which reaches
  # no further than `radius_km`. The obvious alternative — rounding
  # coordinates onto a fixed grid — splits a complex in half whenever it
  # happens to straddle a cell boundary, which is exactly how King's Cross
  # ended up drawn as three separate dots.
  defp cluster_colocated(items, radius_km, stop_of, joins?) do
    indexed = items |> Enum.with_index() |> Map.new(fn {item, index} -> {index, item} end)

    cells =
      Enum.group_by(indexed, fn {_i, item} -> cell(stop_of.(item), radius_km) end, &elem(&1, 0))

    joined_to = fn index ->
      item = Map.fetch!(indexed, index)

      item
      |> stop_of.()
      |> neighbours(cells, radius_km)
      |> Enum.filter(&joins?.(item, Map.fetch!(indexed, &1)))
    end

    {clusters, _visited} =
      indexed
      |> Map.keys()
      |> Enum.sort()
      |> Enum.reduce({[], MapSet.new()}, fn index, {clusters, visited} ->
        if MapSet.member?(visited, index) do
          {clusters, visited}
        else
          {members, visited} = flood([index], joined_to, MapSet.put(visited, index), [])
          {[Enum.map(members, &Map.fetch!(indexed, &1)) | clusters], visited}
        end
      end)

    Enum.reverse(clusters)
  end

  defp flood([], _joined_to, visited, members), do: {members, visited}

  defp flood([index | queue], joined_to, visited, members) do
    found = Enum.reject(joined_to.(index), &MapSet.member?(visited, &1))
    visited = Enum.reduce(found, visited, &MapSet.put(&2, &1))
    flood(found ++ queue, joined_to, visited, [index | members])
  end

  # Cells are just over one radius across, so every stop within the radius is
  # in this cell or one touching it. Each row counts its columns at its own
  # latitude: counted at the stop's, a stop a street further north could be
  # two columns over (New York is that far from Greenwich).
  defp cell(stop, radius_km) do
    row = row(stop, radius_km)
    {column(stop, row, radius_km), row}
  end

  defp row(stop, radius_km) do
    {_kx, ky} = Geometry.km_scale([stop.lon, stop.lat])
    floor(stop.lat * ky / cell_km(radius_km))
  end

  defp column(stop, row, radius_km) do
    {_kx, ky} = Geometry.km_scale([stop.lon, stop.lat])
    {kx, _ky} = Geometry.km_scale([stop.lon, row * cell_km(radius_km) / ky])
    floor(stop.lon * kx / cell_km(radius_km))
  end

  defp cell_km(radius_km), do: radius_km * 1.01

  defp neighbours(stop, cells, radius_km) do
    home = row(stop, radius_km)

    for row <- (home - 1)..(home + 1),
        column = column(stop, row, radius_km),
        dx <- -1..1,
        item <- Map.get(cells, {column + dx, row}, []),
        do: item
  end

  defp distance_km(one, other) do
    {kx, ky} = Geometry.km_scale([one.lon, one.lat])
    :math.sqrt(((one.lon - other.lon) * kx) ** 2 + ((one.lat - other.lat) * ky) ** 2)
  end

  defp within?(one, other, radius_km), do: distance_km(one, other) <= radius_km

  defp station?(stop), do: Enum.any?(stop.categories, &(&1 in @station_categories))

  # One stop standing for all of `stops`, still to be named.
  defp merge_stops([representative | _rest] = stops) do
    %{
      representative
      | categories: stops |> Enum.flat_map(& &1.categories) |> Enum.uniq(),
        departure_ids: Enum.flat_map(stops, & &1.departure_ids),
        lines: stops |> Enum.flat_map(& &1.lines) |> Enum.uniq_by(&line_entry/1),
        # Sit the marker in the middle of the complex rather than on whichever
        # entrance happened to come first, so the dot lands between the
        # platforms it stands for instead of off to one side of them.
        lon: mean(stops, & &1.lon),
        lat: mean(stops, & &1.lat)
    }
  end

  # A marker is named for its stations, given as `{stop, name key}`: a bus
  # stop never names a station.
  defp name_station(marker, stations) do
    entries =
      for {stop, key} <- stations, is_binary(stop.name) do
        %{name: stop.name, lines: drawn_line_count(stop), key: key}
      end

    hub_key = if entries == [], do: StationNames.key(nil), else: StationNames.hub(entries).key

    %{
      marker
      | name: StationNames.label(entries),
        names: entries |> Enum.map(& &1.name) |> Enum.uniq() |> Enum.sort(),
        words: Enum.join(hub_key.words, " "),
        core: Enum.join(hub_key.core, " ")
    }
  end

  defp mean(stops, fun), do: Enum.sum(Enum.map(stops, fun)) / length(stops)

  # A stored line entry, told apart by all that tells drawn lines apart.
  defp line_entry(line) do
    Enum.map([:name, :agency, :category, :color], &line_value(line, &1))
  end

  defp line_identity(line) do
    {line_value(line, :name), line_value(line, :agency)}
  end

  # Counts the lines a passenger sees drawn, which is what makes a station feel
  # like an interchange. Feeds do not count that way: a national-rail operator
  # lists every timetabled service separately, so London Bridge arrives with
  # over two hundred "lines" where the map draws about six. Rail operators
  # collapse to one line each — the same rule `Identity` draws them by — while
  # metro-style lines stay individual.
  defp drawn_line_count(stop) do
    stop.lines
    |> Enum.map(&drawn_line_key/1)
    |> Enum.uniq()
    |> length()
  end

  defp drawn_line_key(line) do
    agency = line_value(line, :agency)

    if Identity.brand_color(agency, line_value(line, :category)),
      do: {:operator, agency},
      else: line_identity(line)
  end

  defp line_value(line, key), do: Map.get(line, key) || Map.get(line, Atom.to_string(key))

  # Where no station names a marker, it takes the name of whichever stop has
  # the most lines.
  defp preferred_station_name(stops) do
    stops
    |> Enum.max_by(&{station_line_count(&1), drawn_line_count(&1), String.length(&1.name || "")})
    |> Map.get(:name)
  end

  defp station_line_count(stop) do
    stop.lines
    |> Enum.filter(&(line_value(&1, :category) in @station_categories))
    |> Enum.map(&drawn_line_key/1)
    |> Enum.uniq()
    |> length()
  end

  defp line_feature(line, feed_id, detail) do
    %{
      type: "Feature",
      geometry: line_geometry(line.geometry, detail),
      properties: %{
        name: line.name,
        long_name: line.long_name,
        agency: line.agency,
        category: line.category,
        # The agency's feed, so the map can say what its rail is called.
        feed: feed_id,
        color: line.color,
        text_color: line.text_color,
        # Bright lines (yellows) get a dark outline on the map.
        light: Identity.luminance(line.color) > 0.5
      }
    }
  end

  defp line_geometry(geometry, :full), do: geometry

  defp line_geometry(geometry, detail) do
    {tolerance, places} = Map.fetch!(@detail, detail)

    # A strand shorter than the rounding collapses to one point and is dropped.
    update_in(geometry.coordinates, fn strands ->
      for strand <- strands,
          simplified = simplify_strand(strand, tolerance, places),
          length(simplified) >= 2,
          do: simplified
    end)
  end

  defp simplify_strand(strand, tolerance, places) do
    strand
    |> Geometry.simplify(tolerance)
    |> Enum.map(fn [lon, lat] -> [Float.round(lon / 1, places), Float.round(lat / 1, places)] end)
    |> Enum.dedup()
  end

  defp stop_feature(%Stop{} = stop, line_index) do
    lines =
      stop.lines
      |> Enum.map(&present_line(&1, line_index))
      |> Enum.uniq_by(&Map.delete(&1, :key))

    %{
      type: "Feature",
      geometry: %{type: "Point", coordinates: [stop.lon, stop.lat]},
      properties:
        %{
          name: stop.name,
          categories: stop.categories,
          lines: lines,
          # Stations serving rail-family modes get the larger "station" marker.
          station: station?(stop),
          # How many services meet here, so the map can draw Bank at the size of
          # the interchange it is rather than as one more dot on the Northern.
          interchange: lines |> Enum.uniq_by(& &1.key) |> length()
        }
        |> put_names(stop)
        |> put_departure_ids(stop.departure_ids)
    }
  end

  # What the map compares to join a station with other agencies'.
  defp put_names(properties, %{names: nil}), do: properties

  defp put_names(properties, stop),
    do: Map.merge(properties, Map.take(stop, [:names, :words, :core]))

  # The stops the station's departures are asked for by
  # (`/api/departures`); a stop with none to show leaves it out.
  defp put_departure_ids(properties, []), do: properties
  defp put_departure_ids(properties, ids), do: Map.put(properties, :ids, ids)

  # A station's route, listed as the line the map draws it in (the same
  # name, agency, category and colour), so picking it there finds it. A route
  # that isn't drawn keeps its own name, with the operator's brand colour, and
  # says that there is nothing to pick.
  # Stored line entries may be atom- or string-keyed (structs vs jsonb).
  defp present_line(line, line_index) do
    entry = Map.new([:name, :agency, :category, :color], &{&1, line_value(line, &1)})

    listed =
      Identity.drawn_line(line_index, entry) ||
        %{
          entry
          | color: Identity.brand_color(entry.agency, entry.category) || entry.color
        }
        |> Map.put(:drawn, false)

    # `key` says which line this is, so the map can recount an interchange
    # after merging stations from several agencies.
    Map.put(listed, :key, drawn_key(listed))
  end

  # An operator's brand-coloured network is one line in each mode.
  defp drawn_key(line) do
    case drawn_line_key(line) do
      {:operator, agency} -> Enum.join(["operator", agency, line.category], "|")
      {name, agency} -> Enum.join([name, agency, line.category, line.color], "|")
    end
  end

  defp feature_collection(features) do
    %{type: "FeatureCollection", features: features}
  end
end
