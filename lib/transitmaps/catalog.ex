defmodule Transitmaps.Catalog do
  @moduledoc """
  The world's public GTFS feeds — one per agency, more or less — from the
  Mobility Database catalog, for the map's agency search.

  The catalog is one CSV listing every known feed with its provider,
  location and a mirrored download on MobilityData's own storage, so the
  server can fetch any agency without hammering (or needing keys for) the
  agency's own site. It is downloaded once a day, cached on disk, and held
  in `:persistent_term` for reads, since every search walks it.
  """

  use GenServer

  alias Transitmaps.{Finder, Search}
  require Logger

  alias Transitmaps.Catalog.Countries
  alias Transitmaps.Gtfs.Csv
  alias Transitmaps.Packages

  @default_source "https://files.mobilitydatabase.org/feeds_v2.csv"

  # Agencies catalogued twice under different downloads of the same data,
  # which would draw every line twice: AVV's feed with and without its stop
  # poles (mdb-1224 is kept).
  @duplicates ~w(mdb-1094)

  # Feeds whose trains the "Shape rail feeds" workflow traces along
  # OpenStreetMap's railways (.github/workflows/shape-feeds.yml), downloaded
  # from its release instead of MobilityData's mirror: national rail feeds
  # that publish no shapes, Lyon's and Eurostar's, which leave some trains
  # unshaped, Sweden's and Norway's, whose trains hop straight between
  # stations, Spain's Cercanías, whose one shape per line leaves out
  # branches, and Finland's trains, which the mirror doesn't carry.
  @shaped ~w(mdb-768 mdb-1089 tdg-83582 mdb-1859 mdb-2898 mdb-2939 mdb-1078 mdb-2653 mdb-2620 mdb-2057 mdb-855 mdb-1102 tdg-82199 tdg-81943)
  @shaped_url "https://github.com/LaggySon/transitmaps/releases/download/shaped-feeds/"

  # Names for national feeds whose catalog listing reads like a dataset
  # title ("Systemaufgaben Kundeninformation SKI+ · Switzerland Aggregate").
  @labels %{
    "mdb-768" => "Deutsche Bahn · Long-distance trains",
    "mdb-1089" => "Germany · Regional trains",
    "tdg-83582" => "SNCF · TGV, Intercités and TER",
    "mdb-1859" => "SNCB / NMBS · Belgian railways",
    "mdb-2898" => "Switzerland · SBB and every Swiss operator",
    "mdb-1102" => "VR · Finland's passenger trains",
    "mdb-2620" => "Renfe · High-speed, long and medium-distance trains",
    "mdb-3191" => "Poland · Every train operator",
    "mdb-2057" => "CP · Comboios de Portugal",
    "mdb-855" => "Trenord · Lombardy's trains"
  }
  @refresh_ms :timer.hours(24)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Agencies whose name or place contains every word of `query`, best
  matches first (see `Transitmaps.Search`), then names that start with the
  query.
  """
  def search(query, limit \\ 20) do
    words = Search.words(query)

    words
    |> Search.scored(feeds(), & &1.search_index)
    |> Enum.sort_by(fn {score, feed} -> {score, not label_starts?(feed, words), feed.label} end)
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 1))
  end

  defp label_starts?(feed, [word | _]), do: String.starts_with?(Search.fold(feed.label), word)

  @doc """
  Every agency matching `words`, as `{rank, entry}` (`Finder.rank/3`), in
  no particular order. `opts` are `Search.score/3`'s and the map's `view:`.
  """
  def matches(words, opts \\ []) do
    for {score, feed} <- Search.scored(words, feeds(), & &1.search_index, opts) do
      near = Finder.near_area(opts[:view], feed.bounds)
      {Finder.rank(score, near, Search.whole?(words, feed.search_index)), feed}
    end
  end

  @doc """
  The agencies whose area has the middle of `view` in it, the smallest area
  first; when none has, those whose area overlaps the view.
  """
  def covering(view, limit \\ 8)

  def covering(nil, _limit), do: []

  def covering(view, limit) do
    {lat, lon} = Finder.middle(view)
    bounded = Enum.filter(feeds(), & &1.bounds)

    found =
      case Enum.filter(bounded, &Finder.contains?(&1.bounds, lat, lon)) do
        [] -> Enum.filter(bounded, &overlaps?(&1.bounds, view))
        around -> around
      end

    found |> Enum.sort_by(&{area(&1.bounds), &1.label}) |> Enum.take(limit)
  end

  defp overlaps?([[west, south], [east, north]], [[left, bottom], [right, top]]),
    do: west <= right and east >= left and south <= top and north >= bottom

  defp area([[west, south], [east, north]]), do: (east - west) * (north - south)

  @doc "The catalog entry with `id`, or nil."
  def get(id), do: Enum.find(feeds(), &(&1.id == id))

  @doc "All usable catalog feeds; empty until the first load completes."
  def feeds, do: :persistent_term.get(__MODULE__, [])

  @doc "Whether the catalog has loaded, so its agencies can be looked up."
  def loaded?, do: :persistent_term.get(__MODULE__, nil) != nil

  @doc """
  The GTFS Realtime trip update URLs the catalog lists for agency
  `catalog_id`: live delays and cancellations for its timetable. Only
  feeds that need no key and are still running are kept.
  """
  def realtime(catalog_id) do
    {__MODULE__, :realtime} |> :persistent_term.get(%{}) |> Map.get(catalog_id, [])
  end

  @doc false
  def parse_realtime(path) do
    path
    |> Path.dirname()
    |> Csv.stream(Path.basename(path))
    |> Stream.filter(&live_trip_updates?/1)
    |> Enum.flat_map(fn row ->
      for static_id <- String.split(row["static_reference"], "|", trim: true),
          do: {static_id, row["urls.direct_download"]}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {static_id, urls} -> {static_id, Enum.uniq(urls)} end)
  end

  defp live_trip_updates?(row) do
    row["data_type"] == "gtfs_rt" and
      "tu" in String.split(row["entity_type"] || "", "|") and
      row["urls.authentication_type"] in [nil, "", "0"] and row["status"] in ["active", ""] and
      present?(row["urls.direct_download"]) and present?(row["static_reference"])
  end

  @doc false
  def parse(path) do
    pinned = Packages.catalog_ids()

    {packed, listed} =
      path
      |> Path.dirname()
      |> Csv.stream(Path.basename(path))
      |> Stream.filter(&downloadable?/1)
      |> Stream.reject(&(&1["id"] in @duplicates))
      |> Enum.split_with(&MapSet.member?(pinned, &1["id"]))

    # A few agencies are catalogued twice under one download; a pack's
    # listing wins.
    (packed ++ Enum.filter(listed, &listed?/1))
    |> Enum.map(&feed/1)
    |> Enum.uniq_by(&(&1.source_url || &1.id))
  end

  # Static GTFS with a copy on MobilityData's mirror, or on our own release.
  defp downloadable?(row) do
    row["data_type"] == "gtfs" and (present?(row["urls.latest"]) or row["id"] in @shaped) and
      String.match?(row["location.country_code"] || "", ~r/^[A-Z]{2}$/)
  end

  # Search offers feeds that are live today and need no key at the source.
  # `Transitmaps.Packages` vouches for its members beyond that.
  defp listed?(row) do
    row["status"] in ["active", ""] and row["urls.authentication_type"] in [nil, "", "0"] and
      not known_shapeless?(row)
  end

  # The map draws only route shapes, so feeds the catalog lists as having
  # none are left out. Many feeds have no features listed at all (Amtrak's
  # does ship shapes); those are offered and checked when imported.
  defp known_shapeless?(row) do
    case presence(row["features"]) do
      nil -> false
      features -> "Shapes" not in String.split(features, "|")
    end
  end

  defp feed(row) do
    provider = presence(row["provider"]) || row["id"]

    label =
      cond do
        label = @labels[row["id"]] -> label
        presence(row["name"]) -> "#{provider} · #{row["name"]}"
        true -> provider
      end

    place =
      [
        presence(row["location.municipality"]),
        presence(row["location.subdivision_name"]),
        Countries.name(row["location.country_code"])
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.join(", ")

    %{
      id: row["id"],
      label: label,
      place: place,
      url:
        if(row["id"] in @shaped, do: @shaped_url <> row["id"] <> ".zip", else: row["urls.latest"]),
      source_url: presence(row["urls.direct_download"]),
      bounds: bounds(row),
      search_index: Search.index([label, place])
    }
  end

  # Where the feed's stops are, as the catalog measured them. A box wider than
  # half the world is a feed with a stray stop, and says nothing.
  defp bounds(row) do
    with {:ok, south} <- degrees(row["location.bounding_box.minimum_latitude"]),
         {:ok, north} <- degrees(row["location.bounding_box.maximum_latitude"]),
         {:ok, west} <- degrees(row["location.bounding_box.minimum_longitude"]),
         {:ok, east} <- degrees(row["location.bounding_box.maximum_longitude"]),
         true <- south < north and west < east and east - west <= 180 do
      [[west, south], [east, north]]
    else
      _ -> nil
    end
  end

  defp degrees(value) do
    case Float.parse(value || "") do
      {number, ""} -> {:ok, number}
      _ -> :error
    end
  end

  defp present?(value), do: presence(value) != nil
  defp presence(value) when value in [nil, ""], do: nil
  defp presence(value), do: value

  # -- loading -----------------------------------------------------------------

  @impl true
  def init(opts) do
    config = Application.get_env(:transitmaps, __MODULE__, [])
    source = Keyword.get(opts, :source, Keyword.get(config, :source, @default_source))

    cache_path =
      Keyword.get(config, :cache_path, Path.join(["priv", "gtfs_cache", "catalog.csv"]))

    {:ok, %{source: source, cache_path: cache_path}, {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, state) do
    load(state)
    {:noreply, state}
  end

  @impl true
  def handle_info(:refresh, state) do
    load(state)
    {:noreply, state}
  end

  # A local source (tests, offline development) is read directly. A remote
  # one is served from the disk cache while it is fresh, re-downloaded once
  # it is a day old, and falls back to the stale copy if the download fails.
  defp load(%{source: source, cache_path: cache_path}) do
    path =
      cond do
        not String.starts_with?(source, "http") -> source
        fresh?(cache_path) -> cache_path
        download(source, cache_path) == :ok -> cache_path
        File.exists?(cache_path) -> cache_path
        true -> nil
      end

    if path do
      feeds = parse(path)
      :persistent_term.put({__MODULE__, :realtime}, parse_realtime(path))
      :persistent_term.put(__MODULE__, feeds)
      Logger.info("Feed catalog loaded: #{length(feeds)} feeds")
      Transitmaps.Agencies.Worker.poke()
    end

    if String.starts_with?(source, "http"), do: Process.send_after(self(), :refresh, @refresh_ms)
  end

  defp fresh?(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> System.os_time(:second) - mtime < div(@refresh_ms, 1000)
      {:error, _} -> false
    end
  end

  defp download(source, cache_path) do
    File.mkdir_p!(Path.dirname(cache_path))
    partial = cache_path <> ".part"

    case Req.get(source, into: File.stream!(partial), raw: true, retry: :transient) do
      {:ok, %{status: 200}} ->
        File.rename!(partial, cache_path)
        :ok

      other ->
        File.rm(partial)
        Logger.warning("Feed catalog download failed: #{inspect(other, limit: 5)}")
        :error
    end
  end
end
