defmodule Transitmaps.LineStops do
  @moduledoc """
  Where a drawn line ends and which stations it calls at.

  The database has no list of a line's stops, so they are worked out when a
  line is asked for. A timetabled feed keeps each station's departures and
  each trip's calls (`Transitmaps.Gtfs.Timetable`): a few of the line's
  stations are read, and from each a couple of trips to every place its
  trains go. TfL's feed has no timetable, so its lines take the stop orders
  TfL publishes (`Transitmaps.Realtime.Tfl.route_sequences/1`).

  The runs found are then pared down to the fewest routes that together
  call everywhere.
  """

  import Ecto.Query

  alias Transitmaps.Display.Identity
  alias Transitmaps.Gtfs.{Feed, Route, Stop, Timetable}
  alias Transitmaps.Realtime.Tfl
  alias Transitmaps.Repo
  alias Transitmaps.StationNames

  # A line's stations read for their trips, the destinations followed from
  # each, and the trips read to each of those, at most.
  @max_stations 80
  @max_pairs 12
  @trips_per_pair 2

  @doc """
  The line of feed `feed_id` the map draws as `category`, `agency`, `name`
  and `color`: `{:ok, %{name, agency, category, color, long_name, routes,
  stations}}`, or `{:error, :not_found}`.

  Each station is `%{id, name, lng, lat}`, and `stations` is all of the
  line's, by name. Each route is one way the line runs, `%{from, to, via,
  trips, stops}`: its stations in order, the names of the first and last,
  how often it was seen, and for two routes with the same ends a stop only
  this one has. A bus or coach line has neither: only rail and ferry stops
  keep timetables.
  """
  def show(feed_id, line) do
    with {:ok, result, _complete?} <- look_up(feed_id, line), do: {:ok, result}
  end

  @doc """
  As `show/2`, also saying whether the answer is complete: not when TfL
  didn't give the line's stop orders, so it can't be kept.
  """
  def look_up(feed_id, %{category: category} = line) do
    with %Feed{} = feed <- Repo.get(Feed, feed_id),
         routes = routes(feed),
         {drawn, undrawn} = Enum.split_with(routes, & &1.drawn?),
         [_ | _] = matching <- matching(drawn, line) do
      {line, group} = {elem(hd(matching), 0), Enum.flat_map(matching, &elem(&1, 1))}

      {runs, stations, complete?} =
        if category in Timetable.categories(),
          do: runs(feed, line, group, Identity.line_index(drawn), undrawn),
          else: {[], [], true}

      {:ok,
       Map.merge(line, %{
         routes: runs,
         stations: stations |> Enum.map(&station/1) |> Enum.sort_by(&{&1.name, &1.id})
       }), complete?}
    else
      _ -> {:error, :not_found}
    end
  end

  # The geometry is megabytes and says nothing about which line a route is
  # part of, so it stays in the database.
  defp routes(feed) do
    from(r in Route,
      where: r.feed_id == ^feed.id,
      select: map(r, [:route_id, :agency_name, :short_name, :long_name, :category, :color]),
      select_merge: %{drawn?: not is_nil(r.geometry)}
    )
    |> Repo.all(timeout: :timer.minutes(1))
  end

  # A query string can't say nil, so a line without an agency has an empty one.
  defp matching(routes, wanted) do
    Enum.filter(Identity.line_routes(routes), fn {line, _group} ->
      line.category == wanted.category and (line.agency || "") == (wanted.agency || "") and
        line.name == wanted.name and line.color == wanted.color
    end)
  end

  # `index` says which line a station's entry is part of. A route no track was
  # found for is part of one as well: its trains stop at the line's stations.
  defp runs(feed, line, group, index, undrawn) do
    line = Map.delete(line, :long_name)
    stations = line_stations(feed, index, line)

    hidden =
      Enum.filter(undrawn, &(Identity.drawn_line(index, Identity.station_entry(&1)) == line))

    route_ids = MapSet.new(group ++ hidden, & &1.route_id)

    {found, rank, complete?} =
      if Tfl.feed?(feed) do
        {orders, complete?} = tfl_orders(route_ids)
        # Every order counts once, so the longest come first.
        {orders, &{-length(&1.ids), -trips(&1)}, complete?}
      else
        {timetable_runs(feed, stations, route_ids), &{-trips(&1), -length(&1.ids)}, true}
      end

    rows = rows(feed, stations, found)

    runs =
      found
      |> Enum.map(fn {count, ids} -> {count, ids |> Enum.filter(&rows[&1]) |> Enum.dedup()} end)
      |> join()
      |> cover(rank)
      |> Enum.map(&route(&1, rows))
      |> name_vias()

    {runs, stations, complete?}
  end

  # The line's stations: those with a stored entry that is part of it. The
  # entries are of its own agency and mode, which leaves out most of a
  # country's stations before they are read.
  defp line_stations(feed, index, line) do
    from(s in Stop,
      where: s.feed_id == ^feed.id,
      where:
        fragment(
          "EXISTS (SELECT 1 FROM unnest(?) line WHERE line->>'category' = ? AND line->>'agency' IS NOT DISTINCT FROM ?)",
          s.lines,
          ^line.category,
          ^line.agency
        ),
      order_by: s.id,
      select: %{
        id: s.id,
        stop_id: s.stop_id,
        name: s.name,
        lng: s.lon,
        lat: s.lat,
        lines: s.lines
      }
    )
    |> Repo.all(timeout: :timer.minutes(1))
    |> Enum.filter(fn stop -> Enum.any?(stop.lines, &on_line?(&1, index, line)) end)
  end

  # Stored line entries are string-keyed (jsonb).
  defp on_line?(stored, index, line) do
    entry = %{
      name: stored["name"],
      agency: stored["agency"],
      category: stored["category"],
      color: stored["color"]
    }

    Identity.drawn_line(index, entry) == line
  end

  # The stations the runs call at, by stop id: the line's own, and any other
  # a trip stops at.
  defp rows(feed, stations, found) do
    known = Map.new(stations, &{&1.stop_id, &1})
    others = for {_count, ids} <- found, id <- ids, not is_map_key(known, id), uniq: true, do: id

    from(s in Stop,
      where: s.feed_id == ^feed.id and s.stop_id in ^others,
      select: {s.stop_id, %{id: s.id, name: s.name, lng: s.lon, lat: s.lat}}
    )
    |> Repo.all()
    |> Map.new()
    |> Map.merge(known)
  end

  defp station(row),
    do: %{id: row.id, name: StationNames.display(row.name), lng: row.lng, lat: row.lat}

  # -- runs from the timetable ---------------------------------------------------

  # `{times seen, station stop ids}` of trips read from the line's stations,
  # those with most lines first, until every station is on one of them.
  defp timetable_runs(%{trip_buckets: nil}, _stations, _route_ids), do: []

  defp timetable_runs(feed, stations, route_ids) do
    start = %{runs: [], covered: MapSet.new(), buckets: %{}, read: 0}

    stations
    |> Enum.sort_by(&(-length(&1.lines)))
    |> Enum.reduce_while(start, fn station, acc ->
      cond do
        acc.read >= @max_stations -> {:halt, acc}
        MapSet.member?(acc.covered, station.stop_id) -> {:cont, acc}
        true -> {:cont, read_station(acc, feed, station, route_ids)}
      end
    end)
    |> Map.fetch!(:runs)
  end

  defp read_station(acc, feed, station, route_ids) do
    case Repo.one(
           from d in "stop_departures", where: d.stop_id == ^station.id, select: d.departures
         ) do
      nil ->
        acc

      packed ->
        picks = picks(Timetable.unpack(packed), route_ids)
        {runs, buckets} = Enum.map_reduce(picks, acc.buckets, &read_trip(&1, &2, feed))
        called = for {_count, ids} <- runs, id <- ids, into: MapSet.new([station.stop_id]), do: id

        %{
          runs: runs ++ acc.runs,
          covered: MapSet.union(acc.covered, called),
          buckets: buckets,
          read: acc.read + 1
        }
    end
  end

  # The trips to read from a station's timetable: for each route and
  # destination, the two that run on the most days. Those read elsewhere to the
  # same place went another way, as this station wasn't on them.
  defp picks(timetable, route_ids) do
    timetable.trips
    |> Tuple.to_list()
    |> Enum.group_by(fn {_id, line, head, _days} ->
      {elem(timetable.lines, line).route_id, elem(timetable.destinations, head)}
    end)
    |> Enum.filter(fn {{route_id, _head}, _trips} -> MapSet.member?(route_ids, route_id) end)
    |> Enum.sort_by(fn {pair, trips} -> {-length(trips), pair} end)
    |> Enum.take(@max_pairs)
    |> Enum.flat_map(fn {_pair, trips} ->
      trips
      |> Enum.sort_by(fn {_id, _line, _head, days} -> -days_run(days) end)
      |> Enum.take(@trips_per_pair)
      |> Enum.map(fn {trip_id, _line, _head, _days} -> {trip_id, length(trips)} end)
    end)
  end

  defp days_run(days), do: days |> Integer.digits(2) |> Enum.sum()

  # Buckets stay unpacked for the length of the request: the trips of one
  # line often share them.
  defp read_trip({trip_id, count}, buckets, feed) do
    number = Timetable.trip_bucket(trip_id, feed.trip_buckets)

    buckets =
      Map.put_new_lazy(buckets, number, fn ->
        from(t in "trip_calls",
          where: t.feed_id == ^feed.id and t.bucket == ^number,
          select: t.calls
        )
        |> Repo.one!()
        |> Timetable.unpack()
      end)

    {{count, Timetable.trip_stations(buckets[number], trip_id)}, buckets}
  end

  # -- TfL's stop orders ----------------------------------------------------------

  # `{1, station stop ids}` for each order TfL runs the line in, and whether
  # TfL answered for all of it.
  defp tfl_orders(route_ids) do
    answers =
      Enum.map(route_ids, fn "tfl:" <> line -> Tfl.route_sequences(line) end)

    orders =
      for {:ok, %{orders: orders, stations: parents}, _at} <- answers, order <- orders do
        # The map's station for each stop: at an interchange, its hub.
        {1, Enum.map(order, &Map.get(parents, &1, &1))}
      end

    {orders, Enum.all?(answers, &match?({:ok, _, _}, &1))}
  end

  # -- paring the runs down -------------------------------------------------------

  # A run and its reverse are one route, and so is a run whose stops all
  # lie, in order, on a longer one (a short working, an express). Each route
  # keeps how often it was seen running each way, as `fwd` and `bwd`.
  defp join(found) do
    found
    |> Enum.filter(fn {_count, ids} -> length(ids) > 1 end)
    |> Enum.group_by(fn {_count, ids} -> min(ids, Enum.reverse(ids)) end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {_key, [{_, ids} | _] = same} ->
      {fwd, bwd} = Enum.split_with(same, &(elem(&1, 1) == ids))
      %{ids: ids, fwd: count(fwd), bwd: count(bwd)}
    end)
    |> Enum.sort_by(&{-length(&1.ids), -trips(&1)})
    |> Enum.reduce([], &fold/2)
  end

  defp count(runs), do: runs |> Enum.map(&elem(&1, 0)) |> Enum.sum()

  defp trips(route), do: route.fwd + route.bwd

  defp fold(route, kept) do
    reversed = Enum.reverse(route.ids)

    Enum.find_value(Enum.with_index(kept), kept ++ [route], fn {longer, index} ->
      cond do
        within?(route.ids, longer.ids) ->
          List.replace_at(kept, index, add(longer, route.fwd, route.bwd))

        within?(reversed, longer.ids) ->
          List.replace_at(kept, index, add(longer, route.bwd, route.fwd))

        true ->
          nil
      end
    end)
  end

  defp add(route, fwd, bwd), do: %{route | fwd: route.fwd + fwd, bwd: route.bwd + bwd}

  # Whether every stop of the first list is in the second, in that order.
  defp within?([], _longer), do: true
  defp within?(_shorter, []), do: false
  defp within?([stop | shorter], [stop | longer]), do: within?(shorter, longer)
  defp within?(shorter, [_ | longer]), do: within?(shorter, longer)

  # The fewest routes that together call everywhere: in order of `rank`, each
  # that adds a station.
  defp cover(routes, rank) do
    routes
    |> Enum.sort_by(rank)
    |> Enum.reduce({[], MapSet.new()}, fn route, {kept, called} ->
      if Enum.all?(route.ids, &MapSet.member?(called, &1)),
        do: {kept, called},
        else: {[route | kept], Enum.into(route.ids, called)}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # Turned the way most of its trips run.
  defp route(found, rows) do
    ids = if found.bwd > found.fwd, do: Enum.reverse(found.ids), else: found.ids
    stops = Enum.map(ids, &station(rows[&1]))

    %{
      from: hd(stops).name,
      to: List.last(stops).name,
      via: nil,
      trips: trips(found),
      stops: stops
    }
  end

  # Two routes between the same ends are told apart by a stop only one has,
  # the one nearest the middle of its list.
  defp name_vias(routes) do
    ends = &Enum.sort([&1.from, &1.to])
    by_ends = Enum.group_by(routes, ends)

    Enum.map(routes, fn route ->
      others = List.delete(by_ends[ends.(route)], route)
      %{route | via: via(route, others)}
    end)
  end

  defp via(_route, []), do: nil

  defp via(route, others) do
    elsewhere = for other <- others, stop <- other.stops, into: MapSet.new(), do: stop.name
    middle = (length(route.stops) - 1) / 2

    route.stops
    |> Enum.with_index()
    |> Enum.reject(fn {stop, _index} -> MapSet.member?(elsewhere, stop.name) end)
    |> Enum.min_by(fn {_stop, index} -> abs(index - middle) end, fn -> {%{name: nil}, 0} end)
    |> elem(0)
    |> Map.fetch!(:name)
  end
end
