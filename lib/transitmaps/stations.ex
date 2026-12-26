defmodule Transitmaps.Stations do
  @moduledoc """
  The stations of every downloaded agency, so search can take a visitor to
  "King's Cross" or "Gare du Nord" as well as to an agency.

  Only stations of rail-family modes are kept: a city's bus stops would
  outnumber them a hundred to one and turn every search into a list of
  stops called "High Street". Platforms and the same station in several
  agencies' feeds are one entry, joined the way the map joins them
  (`Transitmaps.Gtfs.group_stations/1`).

  `Transitmaps.Finder` keeps the built list.
  """

  import Ecto.Query

  alias Transitmaps.Gtfs.Stop
  alias Transitmaps.{Cities, Finder, Gtfs, Repo, Search, StationNames}

  # In the menu's order.
  @categories ~w(metro tram rail intercity)

  # What a station's lines are listed by when two stations read the same:
  # a handful of names, none as long as a whole journey.
  @line_names 6
  @line_name_length 20

  # How many stations an empty search box lists.
  @listed 20

  @doc """
  Every station matching `words`, as `{rank, entry}` (`Finder.rank/3`), in no
  particular order.
  """
  def matches(words, view, opts \\ []) do
    for {score, entry} <- Search.scored(words, Finder.stations(), & &1.index, opts) do
      near = Finder.near(view, entry.lat, entry.lon)
      {Finder.rank(score, near, Search.whole?(words, entry.index)), entry}
    end
  end

  @doc """
  The stations inside `view` where an agency not in `hidden` runs one of
  `categories`: how many, and the busiest of them.
  """
  def in_view(view, categories, hidden) do
    stations =
      Enum.filter(Finder.stations(), fn entry ->
        Finder.contains?(view, entry.lat, entry.lon) and
          Enum.any?(entry.served, fn {feed_id, category} ->
            category in categories and not MapSet.member?(hidden, feed_id)
          end)
      end)

    {length(stations), stations |> Enum.sort_by(&{-&1.lines, &1.name}) |> Enum.take(@listed)}
  end

  @doc false
  def build do
    from(s in Stop,
      where: fragment("? && ?", s.categories, ^@categories) and not is_nil(s.name),
      select: %{
        feed_id: s.feed_id,
        name: s.name,
        lat: s.lat,
        lon: s.lon,
        categories: s.categories,
        lines: s.lines
      }
    )
    |> Repo.all(timeout: :timer.minutes(2))
    |> Gtfs.group_stations()
    |> Enum.map(&entry/1)
  end

  # One station from its group of `{stop, name key}`.
  defp entry(group) do
    stops = Enum.map(group, &elem(&1, 0))
    busiest = Enum.max_by(stops, &length(&1.lines))

    name =
      group
      |> Enum.map(fn {stop, key} -> %{name: stop.name, lines: length(stop.lines), key: key} end)
      |> StationNames.label()

    city = Cities.at(busiest.lat, busiest.lon)
    place = city && Cities.label(city)

    # Which agency runs which mode there.
    served =
      for stop <- stops,
          category <- stop.categories,
          category in @categories,
          uniq: true,
          do: {stop.feed_id, category}

    %{
      key: "station-#{:erlang.phash2({name, busiest.lat, busiest.lon})}",
      name: name,
      stop_name: busiest.name,
      place: place,
      lat: busiest.lat,
      lon: busiest.lon,
      categories: Enum.filter(@categories, &List.keymember?(served, &1, 1)),
      served: Enum.sort(served),
      lines: length(busiest.lines),
      line_names: line_names(stops),
      index: Search.index(Enum.uniq(Enum.map(stops, & &1.name) ++ [name]), [place])
    }
  end

  # The short names of the rail lines calling, in natural order ("2" before
  # "10"). Stored line entries are jsonb, so string-keyed.
  defp line_names(stops) do
    names =
      for stop <- stops,
          %{"name" => name, "category" => category} <- stop.lines,
          category in @categories and is_binary(name),
          String.length(name) <= @line_name_length,
          uniq: true,
          do: name

    names |> Enum.sort_by(&natural/1) |> Enum.take(@line_names)
  end

  defp natural(name), do: name |> String.downcase() |> parts()

  # Its numbers as numbers, the rest letter by letter.
  defp parts(<<digit, _::binary>> = name) when digit in ?0..?9 do
    {number, rest} = Integer.parse(name)
    [number | parts(rest)]
  end

  defp parts(<<letter::utf8, rest::binary>>), do: [<<letter::utf8>> | parts(rest)]
  defp parts(""), do: []
end
