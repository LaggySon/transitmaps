defmodule Transitmaps.Lines do
  @moduledoc """
  The lines the map draws, by name, so search finds the "Northern line" or
  the "7". Buses and coaches are left out: there are too many to tell apart.

  `Transitmaps.Finder` keeps the built list.
  """

  import Ecto.Query

  alias Transitmaps.Display.Identity
  alias Transitmaps.Gtfs.{Feed, Route}
  alias Transitmaps.{Finder, Repo, Search}

  @categories ~w(metro tram rail intercity ferry)

  # The modes people call by their own name; every line is also a "line" and
  # a "train".
  @mode_words ~w(metro tram ferry)

  @doc """
  One entry per drawn line:
  `%{key, name, agency, category, color, feed_id, feed_bounds, route_ids, index}`.
  """
  def build do
    bounds =
      from(f in Feed,
        where: not is_nil(f.min_lon),
        select: {f.id, [[f.min_lon, f.min_lat], [f.max_lon, f.max_lat]]}
      )
      |> Repo.all()
      |> Map.new(fn {id, [southwest, northeast]} -> {id, [southwest, northeast]} end)

    Feed
    |> select([f], f.id)
    |> Repo.all()
    |> Enum.flat_map(&feed_lines(&1, bounds[&1]))
  end

  # The geometry is megabytes and says nothing about which line a route is
  # part of, so it stays in the database.
  defp feed_lines(feed_id, feed_bounds) do
    routes =
      from(r in Route,
        where: r.feed_id == ^feed_id and r.category in ^@categories,
        where: not is_nil(r.geometry),
        select: map(r, [:route_id, :agency_name, :short_name, :long_name, :category, :color])
      )
      |> Repo.all(timeout: :timer.minutes(1))

    for {line, group} <- Identity.line_routes(routes) do
      route_ids = group |> Enum.map(& &1.route_id) |> Enum.sort()
      mode = if line.category in @mode_words, do: line.category

      %{
        key: "line-#{:erlang.phash2({feed_id, route_ids})}",
        name: line.name,
        agency: line.agency,
        category: line.category,
        color: line.color,
        feed_id: feed_id,
        feed_bounds: feed_bounds,
        route_ids: route_ids,
        index: Search.index([line.name, line.long_name], [line.agency, "line", "train", mode])
      }
    end
  end

  @doc """
  Every line matching `words`, as `{rank, entry}` (`Finder.rank/3`), in no
  particular order. A single character only finds the lines called it, of the
  agencies where the map is.
  """
  def matches(words, view, opts \\ []) do
    single? = words |> Enum.join() |> String.length() == 1

    lines = Finder.lines()
    lines = if single?, do: Enum.filter(lines, &called?(&1, words, view)), else: lines

    for {score, entry} <- Search.scored(words, lines, & &1.index, opts) do
      near = Finder.near_area(view, entry.feed_bounds)
      {Finder.rank(score, near, Search.whole?(words, entry.index)), entry}
    end
  end

  defp called?(entry, [word], view) do
    Finder.near_area(view, entry.feed_bounds) == 0 and word in Search.words(entry.name)
  end

  @doc """
  The box around a line, as `[[west, south], [east, north]]`, or nil when its
  routes are gone.
  """
  def bounds(entry) do
    points =
      from(r in Route,
        where: r.feed_id == ^entry.feed_id and r.route_id in ^entry.route_ids,
        where: not is_nil(r.geometry),
        select: r.geometry
      )
      |> Repo.all()
      |> Enum.flat_map(&Enum.concat(&1["coordinates"]))

    if points != [] do
      {west, east} = points |> Enum.map(&Enum.at(&1, 0)) |> Enum.min_max()
      {south, north} = points |> Enum.map(&Enum.at(&1, 1)) |> Enum.min_max()
      [[west, south], [east, north]]
    end
  end
end
