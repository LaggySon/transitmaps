defmodule Transitmaps.Services do
  @moduledoc """
  A trip's whole run, opened from one of a station's departures: every
  stop it calls at on one day, in order, with its times and platforms, and
  live times laid over them where the agency publishes them.

  A departure names its trip with `service` (`Transitmaps.Departures`): the
  feed, the trip, the service day and, for a trip run at a frequency, which
  of its runs (the stop it was listed at and when it leaves there). The
  trip's calls come from its bucket in `trip_calls`
  (`Transitmaps.Gtfs.Timetable.trip/2`).
  """

  import Ecto.Query

  alias Transitmaps.Departures
  alias Transitmaps.Departures.Live
  alias Transitmaps.Gtfs.{Feed, Stop, Timetable}
  alias Transitmaps.Realtime
  alias Transitmaps.Repo
  alias Transitmaps.Services.Path
  alias Transitmaps.Services.Tfl
  alias Transitmaps.StationNames

  @doc """
  The run of trip `trip` of feed `feed` on service day `date`, as
  `{:ok, %{line, turn_up, destination, date, timezone, live, updated_at,
  cancelled, calls}}`, or `{:error, :not_found}`.

  `seq` and `at` (Unix), when given, say when the trip leaves its stop
  `seq`, which picks the run of a trip run at a frequency.

  Each call is `%{name, station, lng, lat, timezone, platform, arrival,
  departure, scheduled, time, delay, status, pickup, drop_off}`: `station` is the
  `stops` row to open it on the map (nil if it has none), `arrival` and
  `departure` are the timetable's Unix times, `scheduled` and `time` the
  time the call is shown at (when it leaves, or arrives at the last stop),
  in the timetable and live, and `status` is one of the departures'
  statuses. A call's `timezone` is its station's, to show its times in (the
  feed's own where the station names none), and the run's `timezone` is its
  first call's. TfL's runs are all in Europe/London and their calls name no
  zone.
  """
  def show(%{feed: feed_id, trip: trip_id, date: %Date{} = date} = service) do
    if Tfl.trip?(trip_id),
      do: tfl(feed_id, &Tfl.show(&1, service)),
      else: timetable_show(feed_id, trip_id, date, service)
  end

  defp timetable_show(feed_id, trip_id, date, service) do
    with %Feed{trip_buckets: count} = feed when is_integer(count) <- Repo.get(Feed, feed_id),
         bucket when is_binary(bucket) <- read_bucket(feed, trip_id),
         %{} = trip <- Timetable.trip(bucket, trip_id) do
      {:ok, present(feed, trip, trip_id, date, service)}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  When a departure's `service` leaves its first stop and reaches its last by
  the timetable, as `{from, to}` in Unix time, or nil when it has no
  timetable.
  """
  def ends(%{feed: feed_id, trip: trip_id, date: date} = service) do
    with %Feed{trip_buckets: count} = feed when is_integer(count) <- Repo.get(Feed, feed_id),
         bucket when is_binary(bucket) <- read_bucket(feed, trip_id),
         %{calls: [_ | _] = calls} <- Timetable.trip(bucket, trip_id),
         [first, last] = [List.first(calls), List.last(calls)],
         from when is_integer(from) <- first.departure || first.arrival,
         to when is_integer(to) <- last.arrival || last.departure do
      timezone = Departures.valid_timezone(feed.timezone)
      date = Date.from_iso8601!(date)

      base =
        Departures.service_day_start(date, timezone) + offset(calls, date, timezone, service)

      {base + from, base + to}
    else
      _ -> nil
    end
  end

  @doc """
  The track trip `trip` of feed `feed` runs, as a GeoJSON feature
  collection: one MultiLineString with the trip's line (`name`, `agency`,
  `category`, `color`) as its properties, or none when no drawn track joins
  its stops (`Transitmaps.Services.Path`). `{:error, :not_found}` when the
  feed has no such trip.

  The collection's `stops` are the stations it calls at, in order, as Point
  features (`name`, `station`, the `stops` row's id, and `terminus` for its
  first and last), for the map to mark along the track, even where no track
  was found.
  """
  def path(%{feed: feed_id, trip: trip_id} = service) do
    if Tfl.trip?(trip_id),
      do: tfl(feed_id, &Tfl.path(&1, service)),
      else: timetable_path(feed_id, trip_id)
  end

  # TfL's trains have no timetable; their runs are built live.
  defp tfl(feed_id, run) do
    case Repo.get(Feed, feed_id) do
      %Feed{name: "tfl"} = feed -> run.(feed)
      _ -> {:error, :not_found}
    end
  end

  defp timetable_path(feed_id, trip_id) do
    with %Feed{trip_buckets: count} = feed when is_integer(count) <- Repo.get(Feed, feed_id),
         bucket when is_binary(bucket) <- read_bucket(feed, trip_id),
         %{} = trip <- Timetable.trip(bucket, trip_id) do
      stations = stations(feed, trip.calls)

      stops =
        Enum.map(trip.calls, fn call ->
          case Map.get(stations, call.station) do
            %{lng: lng, lat: lat} when is_number(lng) and is_number(lat) -> {lng, lat}
            _ -> nil
          end
        end)

      features =
        case Path.build(feed.id, trip.line, stops) do
          [] ->
            []

          strands ->
            [
              %{
                type: "Feature",
                geometry: %{type: "MultiLineString", coordinates: strands},
                properties: Departures.present_line(trip.line)
              }
            ]
        end

      {:ok,
       %{type: "FeatureCollection", features: features, stops: stop_points(trip.calls, stations)}}
    else
      _ -> {:error, :not_found}
    end
  end

  # The stations a trip calls at that are on the map, once each.
  defp stop_points(calls, stations) do
    points =
      calls
      |> Enum.map(&Map.get(stations, &1.station))
      |> Enum.filter(&match?(%{lng: lng, lat: lat} when is_number(lng) and is_number(lat), &1))
      |> Enum.uniq_by(& &1.id)

    last = length(points) - 1

    points
    |> Enum.with_index()
    |> Enum.map(fn {station, index} ->
      %{
        type: "Feature",
        geometry: %{type: "Point", coordinates: [station.lng, station.lat]},
        properties: %{name: station.name, station: station.id, terminus: index in [0, last]}
      }
    end)
  end

  defp read_bucket(feed, trip_id) do
    bucket = Timetable.trip_bucket(trip_id, feed.trip_buckets)

    from(t in "trip_calls",
      where: t.feed_id == ^feed.id and t.bucket == ^bucket,
      select: t.calls
    )
    |> Repo.one()
  end

  defp present(feed, trip, trip_id, date, service) do
    timezone = Departures.valid_timezone(feed.timezone)

    base =
      Departures.service_day_start(date, timezone) + offset(trip.calls, date, timezone, service)

    stations = stations(feed, trip.calls)
    last = length(trip.calls) - 1

    {update, live, updated_at} = live_update(feed, trip_id, date)

    calls =
      trip.calls
      |> Enum.with_index()
      |> Enum.map(fn {call, index} ->
        station = Map.get(stations, call.station)
        present_call(call, index == last, base, update, station, timezone)
      end)

    %{
      line: Departures.present_line(trip.line),
      turn_up: Departures.turn_up?(trip.line),
      destination: StationNames.display(trip.headsign || List.last(calls)[:name]),
      date: Date.to_iso8601(date),
      timezone: List.first(calls)[:timezone] || timezone,
      live: live,
      updated_at: updated_at,
      cancelled: match?(%{cancelled: true}, update),
      calls: calls
    }
  end

  # A trip run at a frequency is stored once, at its first run's times; the
  # departure it was opened from says how much later this run is.
  defp offset(calls, date, timezone, %{seq: seq, at: at}) when is_integer(at) do
    case Enum.find(calls, &(&1.seq == seq)) do
      %{} = call ->
        case call.departure || call.arrival do
          nil -> 0
          seconds -> at - (Departures.service_day_start(date, timezone) + seconds)
        end

      nil ->
        0
    end
  end

  defp offset(_calls, _date, _timezone, _service), do: 0

  defp stations(feed, calls) do
    station_ids = calls |> Enum.map(& &1.station) |> Enum.uniq()

    from(s in Stop,
      where: s.feed_id == ^feed.id and s.stop_id in ^station_ids,
      select: {s.stop_id, %{id: s.id, name: s.name, lng: s.lon, lat: s.lat, timezone: s.timezone}}
    )
    |> Repo.all()
    |> Map.new(fn {id, station} ->
      {id, %{station | name: StationNames.display(station.name)}}
    end)
  end

  defp live_update(feed, trip_id, date) do
    if Realtime.sources(feed) == [] do
      {nil, "none", nil}
    else
      case Realtime.updates(feed, [trip_id]) do
        {:ok, updates, at} -> {Live.update_for(updates, trip_id, date), "live", at}
        :none -> {nil, "none", nil}
        :unavailable -> {nil, "unavailable", nil}
      end
    end
  end

  defp present_call(call, last?, base, update, station, feed_zone) do
    arrival = call.arrival && base + call.arrival
    departure = call.departure && base + call.departure

    # A call is shown at the time it leaves, but at the last stop at the
    # time it arrives.
    {scheduled, event} =
      if last? or departure == nil,
        do: {arrival || departure, :arrival},
        else: {departure, :departure}

    live =
      if scheduled,
        do:
          Live.delay(update, %{seq: call.seq, stop_id: call.stop_id, scheduled: scheduled}, event)

    {time, delay, status} =
      case live do
        :cancelled -> {scheduled, nil, "cancelled"}
        {:delay, delay} -> {scheduled + delay, delay, Live.status(delay)}
        nil -> {scheduled, nil, "scheduled"}
      end

    %{
      name: (station && station.name) || StationNames.display(call.name),
      station: station && station.id,
      lng: station && station.lng,
      lat: station && station.lat,
      timezone: Departures.valid_timezone((station && station.timezone) || feed_zone),
      platform: call.platform,
      arrival: arrival,
      departure: departure,
      scheduled: scheduled,
      time: time,
      delay: delay,
      status: status,
      pickup: call.pickup,
      drop_off: call.drop_off
    }
  end
end
