defmodule Transitmaps.LineFixture do
  @moduledoc """
  Imports a feed of numbered stations and the trips a test describes, for
  asking where its lines end and stop.
  """

  alias Transitmaps.GtfsFixture
  alias Transitmaps.Gtfs.Importer

  @today ~D[2026-03-02]

  @calendar {"calendar.txt",
             "service_id,monday,tuesday,wednesday,thursday,friday,saturday,sunday,start_date,end_date\n" <>
               "S1,1,1,1,1,1,1,1,20260101,20261231\n"}

  @doc """
  Imports feed `name` into `dir`. `routes` are `{short_name, color}`, and
  `trips` `{route short name, station numbers it calls at, in order}`, or with a
  third element the headsign it says, else its last station. With
  `calendar: false` no trip runs, so the feed has no timetable, and `:agency`
  names another agency than "Tiny Rail".
  """
  def import!(dir, name, routes, trips, opts \\ []) do
    count = trips |> Enum.flat_map(&elem(&1, 1)) |> Enum.max()
    stops = for i <- 1..count, do: {-0.20 + i * 0.02, 51.50 + i * 0.005}

    numbered =
      trips
      |> Enum.map(fn
        {route, calls} -> {route, calls, "Station #{List.last(calls)}"}
        trip -> trip
      end)
      |> Enum.with_index(1)

    files = [
      {"routes.txt",
       "route_id,agency_id,route_short_name,route_long_name,route_type,route_color\n" <>
         Enum.map_join(routes, fn {short, color} ->
           "#{short},A1,#{short},,2,#{color}\n"
         end)},
      {"trips.txt",
       "route_id,service_id,trip_id,trip_headsign,shape_id\n" <>
         Enum.map_join(numbered, fn {{route, _calls, headsign}, i} ->
           "#{route},S1,X#{i},#{headsign},SH1\n"
         end)},
      {"stop_times.txt",
       "trip_id,arrival_time,departure_time,stop_id,stop_sequence\n" <>
         Enum.map_join(numbered, fn {{_route, calls, _headsign}, i} ->
           calls
           |> Enum.with_index(1)
           |> Enum.map_join(fn {station, seq} ->
             time = "08:#{String.pad_leading("#{seq}", 2, "0")}:00"
             "X#{i},#{time},#{time},ST#{station},#{seq}\n"
           end)
         end)}
    ]

    files = if Keyword.get(opts, :calendar, true), do: [@calendar | files], else: files

    zip =
      GtfsFixture.write!(
        Path.join(dir, "#{name}.zip"),
        [stops: stops, files: files] ++ Keyword.take(opts, [:agency])
      )

    {:ok, feed} = Importer.import_feed(name, zip, today: @today)
    feed
  end

  @doc "The line of the fixture's agency named `name`, as `LineStops.show/2` takes it."
  def line(name, color), do: %{category: "rail", agency: "Tiny Rail", name: name, color: color}
end
