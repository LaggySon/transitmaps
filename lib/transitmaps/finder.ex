defmodule Transitmaps.Finder do
  @moduledoc """
  The one search over everything: cities, stations, lines, agencies and
  regional packs, preferring what is near what the map shows.

  It keeps the lists of stations (`Transitmaps.Stations`) and lines
  (`Transitmaps.Lines`). They live in `:persistent_term`, so a search reads
  them without copying, and are rebuilt when an agency lands and every hour
  (imports can run in another VM, whose broadcasts don't reach this one).
  With the index off (in tests), each search builds them in the calling
  process, so the database sandbox applies.

  Whoever shows results can `subscribe/0` to hear of rebuilt lists.

  A view is `[[west, south], [east, north]]`, or nil while the map hasn't
  said what it shows.
  """

  use GenServer

  require Logger

  alias Transitmaps.Gtfs.RouteTypes
  alias Transitmaps.{Agencies, Catalog, Cities, Geometry, Lines, Search, Stations}

  @refresh_ms :timer.hours(1)
  @lists [Stations, Lines]
  @topic "search"

  # Every word is looked for in tens of thousands of names, so a pasted text
  # is searched for by its first few.
  @max_words 10

  # Beyond this far from the middle of the view, a place isn't nearby.
  @nearby_km 150

  # In the order groups take when they match equally well.
  @groups [
    {:city, "Cities", 3},
    {:station, "Stations", 8},
    {:line, "Lines", 4},
    {:agency, "Agencies", 8},
    {:package, "Regional packs", 3}
  ]

  @covering 8

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Every station (`Transitmaps.Stations.build/0`)."
  def stations, do: kept(Stations)

  @doc "Every drawn line (`Transitmaps.Lines.build/0`)."
  def lines, do: kept(Lines)

  defp kept(list) do
    if enabled?(), do: :persistent_term.get({__MODULE__, list}, []), else: list.build()
  end

  defp enabled?, do: indexed?() and Process.whereis(__MODULE__) != nil

  defp indexed?, do: Application.get_env(:transitmaps, :station_index, true)

  @doc "Subscribes the caller to `:search_lists_changed`."
  def subscribe, do: Phoenix.PubSub.subscribe(Transitmaps.PubSub, @topic)

  # -- searching ---------------------------------------------------------------

  @doc """
  What `query` finds. `context` is
  `%{view: view | nil, feeds: Agencies.list_feeds(), packages: Agencies.packages()}`.

  Returns `%{groups: groups, close?: boolean}`: a group is
  `%{kind, label, results}` and a result `%{key, kind, name, meta, entry}`,
  best first. `close?` says that nothing matched as typed, and these are the
  close spellings.
  """
  def search(query, context) do
    words = query |> Search.words() |> Enum.take(@max_words)

    case words |> Enum.join() |> String.length() do
      0 ->
        %{groups: [], close?: false}

      1 ->
        # Only a line is called by one character ("7", "A").
        %{groups: groups([:line], words, context, []), close?: false}

      _ ->
        kinds = Enum.map(@groups, &elem(&1, 0))

        case groups(kinds, words, context, []) do
          [] ->
            groups = groups(kinds, words, context, fuzzy: true)
            %{groups: groups, close?: groups != []}

          groups ->
            %{groups: groups, close?: false}
        end
    end
  end

  # The kinds that find something, the one with the best match first.
  defp groups(kinds, words, context, opts) do
    for {kind, label, limit} <- @groups,
        kind in kinds,
        found = best(kind, words, context, opts, limit),
        found != [] do
      [{rank, _result} | _] = found
      {rank, %{kind: kind, label: label, results: told_apart(Enum.map(found, &elem(&1, 1)))}}
    end
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  # A kind's best matches, as `{rank, result}`. Equal ranks go by population,
  # by number of lines, and otherwise by name.
  defp best(:city, words, context, opts, limit) do
    for {score, city} <- Search.scored(words, Cities.all(), & &1.index, opts) do
      near = near(context.view, city.lat, city.lon)
      {rank(score, near, Search.whole?(words, city.index)), city}
    end
    |> take(limit, &(-&1.population), &result(:city, &1.key, &1.name, &1.place, &1))
  end

  defp best(:station, words, context, opts, limit) do
    words
    |> Stations.matches(context.view, opts)
    |> take(limit, &{-&1.lines, &1.name}, &station_result(&1, context.feeds))
  end

  defp best(:line, words, context, opts, limit) do
    words
    |> Lines.matches(context.view, opts)
    |> one_per_line()
    |> take(limit, & &1.name, fn line ->
      agency = if line.agency != line.name, do: line.agency
      mode = mode_label(line.category, [line.feed_id], context.feeds)
      meta = join([mode, agency])
      result(:line, line.key, line.name, meta, line)
    end)
  end

  defp best(:agency, words, context, opts, limit) do
    opts = Keyword.put(opts, :view, context.view)

    (on_map_matches(context.feeds, words, opts) ++ Catalog.matches(words, opts))
    |> take(limit, & &1.label, &agency_result/1)
  end

  defp best(:package, words, context, opts, limit) do
    for package <- context.packages,
        index = Search.index([package.label, package.place, package.keywords]),
        score <- [Search.score(words, index, opts)],
        score != nil do
      near = near_area(context.view, package.bounds)
      {rank(score, near, Search.whole?(words, index)), package}
    end
    |> take(limit, & &1.label, fn package ->
      meta = join([agencies_count(length(package.catalog_ids)), package.place])
      result(:package, "package-#{package.id}", package.label, meta, package)
    end)
  end

  # A line can be in several agencies' data, and is one result: the best
  # match. An operator drawn as one line ("Elizabeth line") is another
  # agency's line of that name in the same area.
  defp one_per_line(matches) do
    of_agencies =
      for {_rank, line} <- matches, line.agency != line.name do
        {{line.name, line.category}, line.feed_bounds}
      end
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    matches
    |> Enum.reject(fn {_rank, line} ->
      line.agency == line.name and
        of_agencies
        |> Map.get({line.name, line.category}, [])
        |> Enum.any?(&overlaps?(&1, line.feed_bounds))
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.uniq_by(fn {_rank, line} -> {line.name, line.agency, line.category} end)
  end

  defp take(matches, limit, tiebreak, to_result) do
    matches
    |> Enum.sort_by(fn {rank, entry} -> {rank, tiebreak.(entry)} end)
    |> Enum.take(limit)
    |> Enum.map(fn {rank, entry} -> {rank, to_result.(entry)} end)
  end

  # Hand-curated agencies aren't in the catalog, so search finds them among
  # what is already on the map, shaped like catalog results.
  defp on_map_matches(feeds, words, opts) do
    for feed <- feeds,
        is_nil(feed.catalog_id),
        index = Search.index([feed.label]),
        score <- [Search.score(words, index, opts)],
        score != nil do
      near = near_area(opts[:view], feed.bounds)
      entry = %{id: "on-map-#{feed.id}", label: feed.label, place: "On the map", feed_id: feed.id}
      {rank(score, near, Search.whole?(words, index)), entry}
    end
  end

  defp result(kind, key, name, meta, entry),
    do: %{key: key, kind: kind, name: name, meta: meta, entry: entry}

  defp station_result(station, feeds) do
    meta = join([station.place | station_modes(station, feeds)])
    result(:station, station.key, station.name, meta, station)
  end

  @doc """
  What a station's modes are called. Its rail is National Rail when a British
  feed runs it there, whoever else does.
  """
  def station_modes(station, feeds) do
    Enum.map(station.categories, fn category ->
      feed_ids = for {feed_id, ^category} <- station.served, do: feed_id
      mode_label(category, feed_ids, feeds)
    end)
  end

  defp mode_label(category, feed_ids, feeds) do
    national? = Enum.any?(feeds, &(&1.id in feed_ids and Agencies.national_rail?(&1)))
    RouteTypes.label(category, national?)
  end

  defp agency_result(agency),
    do: result(:agency, "agency-#{agency.id}", agency.label, agency.place, agency)

  defp join(parts), do: parts |> Enum.reject(&is_nil/1) |> Enum.join(" · ")

  defp agencies_count(1), do: "1 agency"
  defp agencies_count(count), do: "#{count} agencies"

  # Stations that read the same are told apart by their lines.
  defp told_apart(results) do
    read = Enum.frequencies_by(results, &{&1.name, &1.meta})

    Enum.map(results, fn
      %{kind: :station, entry: %{line_names: [_ | _] = lines}} = result ->
        if read[{result.name, result.meta}] > 1,
          do: %{result | meta: join([result.meta, Enum.join(lines, " ")])},
          else: result

      result ->
        result
    end)
  end

  # -- an empty box ------------------------------------------------------------

  @doc """
  What an empty search box lists: `%{stations: {count, results}}`, the
  stations in view (see `Stations.in_view/3`). Where there are none, also
  `agencies:` the catalog's agencies for the place that aren't on the map.
  """
  def nearby(%{view: view, feeds: feeds}, categories, hidden) do
    {count, stations} =
      if view, do: Stations.in_view(view, categories, hidden), else: {0, []}

    listed = %{stations: {count, told_apart(Enum.map(stations, &station_result(&1, feeds)))}}

    if stations == [],
      do: Map.put(listed, :agencies, not_on_map(view, feeds)),
      else: listed
  end

  defp not_on_map(view, feeds) do
    view
    |> Catalog.covering(MapSet.new(feeds, & &1.catalog_id), @covering)
    |> Enum.map(&agency_result/1)
  end

  # -- ranking -----------------------------------------------------------------

  @doc """
  Where a match sorts, lowest first: by its `Search.score/3`, then how near it
  is (`near/3`, `near_area/2`), then whether the query is its whole name.
  """
  def rank(score, near, whole?), do: {score, near, if(whole?, do: 0, else: 1)}

  @doc "How near a point is: 0 in view, 1 close by or view unknown, 2 far."
  def near(nil, _lat, _lon), do: 1

  def near(view, lat, lon) do
    cond do
      contains?(view, lat, lon) -> 0
      km_from_middle(view, lat, lon) <= @nearby_km -> 1
      true -> 2
    end
  end

  @doc """
  How near an agency's or pack's area is: 0 when it has the middle of the view
  in it, else 2, and 1 while the view is unknown.
  """
  def near_area(nil, _bounds), do: 1
  def near_area(_view, nil), do: 2

  def near_area(view, bounds) do
    {lat, lon} = middle(view)
    if contains?(bounds, lat, lon), do: 0, else: 2
  end

  @doc false
  def contains?([[west, south], [east, north]], lat, lon),
    do: lat >= south and lat <= north and lon >= west and lon <= east

  @doc false
  def overlaps?([[west, south], [east, north]], [[left, bottom], [right, top]]),
    do: west <= right and east >= left and south <= top and north >= bottom

  @doc false
  def middle([[west, south], [east, north]]), do: {(south + north) / 2, (west + east) / 2}

  defp km_from_middle(view, lat, lon) do
    {middle_lat, middle_lon} = middle(view)
    {kx, ky} = Geometry.km_scale([middle_lon, middle_lat])
    :math.sqrt(((lon - middle_lon) * kx) ** 2 + ((lat - middle_lat) * ky) ** 2)
  end

  # -- keeping the lists -------------------------------------------------------

  @impl true
  def init(nil) do
    if indexed?() do
      Agencies.subscribe()
      send(self(), :rebuild)
    end

    {:ok, nil}
  end

  @impl true
  def handle_info(:rebuild, state) do
    rebuild()
    Process.send_after(self(), :rebuild, @refresh_ms)
    {:noreply, state}
  end

  def handle_info(:feeds_changed, state) do
    # One rebuild does for every agency that landed during the last one.
    drop_waiting(:feeds_changed)
    rebuild()
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp drop_waiting(message) do
    receive do
      ^message -> drop_waiting(message)
    after
      0 -> :ok
    end
  end

  # One list failing leaves the other to be rebuilt.
  defp rebuild do
    changed = Enum.map(@lists, &rebuild/1)

    if Enum.any?(changed),
      do: Phoenix.PubSub.local_broadcast(Transitmaps.PubSub, @topic, :search_lists_changed)
  end

  # Whether the list is another one now. A changed :persistent_term makes
  # every process scan for the old term, so an unchanged list is left alone.
  defp rebuild(list) do
    built = list.build()
    changed? = built != :persistent_term.get({__MODULE__, list}, nil)
    if changed?, do: :persistent_term.put({__MODULE__, list}, built)
    changed?
  rescue
    error ->
      Logger.warning("Search list of #{inspect(list)} not rebuilt: #{Exception.message(error)}")
      false
  end
end
