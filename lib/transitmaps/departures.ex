defmodule Transitmaps.Departures do
  @moduledoc """
  A station's next departures: its timetable (`Transitmaps.Gtfs.Timetable`)
  with live times laid over it where the agency publishes them
  (`Transitmaps.Realtime`), or TfL's live arrivals at its stations
  (`Transitmaps.Realtime.Tfl`).

  The map's station markers merge stops of several agencies, so a request
  names every stop under a marker and gets one list back, in time order.
  Metro, tram and bus trains, and any with no timetable, are turn-up
  services: they are ordered by when they will really leave. The rest keep
  their timetable order.

  A timetable counts each day's times from noon minus 12 hours, local
  time, so a train "at 25:10" on Monday leaves at ten past one on Tuesday
  morning, and the count stays right across a change of clocks.
  """

  import Ecto.Query

  alias Transitmaps.Departures.Live
  alias Transitmaps.Display.Identity
  alias Transitmaps.Gtfs.{RouteTypes, Stop, Timetable}
  alias Transitmaps.Realtime
  alias Transitmaps.Realtime.Tfl
  alias Transitmaps.Repo
  alias Transitmaps.Search
  alias Transitmaps.Services
  alias Transitmaps.StationNames

  @max_stops 24
  @max_limit 60
  @default_limit 10

  # A late train is still to come. Its timetable is read this far back when
  # live times could have it running late.
  @late_window 3 * 3600

  # How far ahead of its timetable a train can run.
  @early_window 15 * 60

  # How far apart two agencies' times for one train can be at its ends.
  @same_run 5 * 60

  @turn_up_categories ~w(metro tram bus)
  @rail_family ~w(metro tram rail intercity)

  @doc """
  The next departures from stops `stop_ids` (`stops` rows), at most
  `:limit` of them (default #{@default_limit}, at most #{@max_limit}), as
  `%{departures, more, timezone, live, missing, updated_at, timetable, now}`:

    * `departures` — `%{time, scheduled, delay, status, destination,
      platform, line, service, turn_up}`, `time` (when it leaves, live or not) and
      `scheduled` as Unix times and `status` one of `"on_time"`, `"late"`,
      `"early"`, `"cancelled"`, `"scheduled"` (no live time) or `"live"` (a
      live time with no timetable to compare to), and `service` what
      `Transitmaps.Services.show/2` opens the trip's whole run with (nil
      for TfL's live arrivals) and `turn_up` whether riders go by the wait
      rather than the timetable
    * `more` — whether later departures were left out
    * `timezone` — the stations' time zone, to show the times in (the most
      common one where they differ)
    * `live` — `"live"` when live times came in, `"unavailable"` when the
      agency's live feed couldn't be reached, `"none"` when it has none
    * `missing` — the agencies whose live feed couldn't be reached, also
      when another's could
    * `updated_at` — when the live times were fetched (Unix), or nil
    * `timetable` — `"ok"`, `"expired"` (the import is older than its
      timetable runs), or `"none"`
    * `now` — the time (Unix) the list was made, to count from

  `:now` sets the time (Unix) the departures follow (in tests).
  """
  def list(stop_ids, opts \\ []) do
    now = Keyword.get(opts, :now, System.os_time(:second))
    limit = opts |> Keyword.get(:limit, @default_limit) |> min(@max_limit) |> max(1)

    stops = load(Enum.take(stop_ids, @max_stops))

    results =
      stops
      |> Enum.group_by(fn {_stop, feed, _departures} -> feed end, fn {stop, _feed, departures} ->
        {stop, departures}
      end)
      |> Enum.map(fn {feed, feed_stops} ->
        result = feed_departures(feed, feed_stops, now, limit)
        departures = Enum.map(result.departures, &Map.put(&1, :feed, feed))
        Map.merge(result, %{feed: feed, departures: departures})
      end)

    departures =
      results
      |> Enum.flat_map(& &1.departures)
      |> drop_doubles()
      |> Enum.filter(&(&1.time >= now or (&1.status == "cancelled" and &1.scheduled >= now)))
      |> Enum.map(&Map.put(&1, :turn_up, turn_up?(&1.line) or &1.scheduled == nil))
      # A timetabled train keeps its place and says how late it is; a turn-up
      # one is listed where it will leave.
      |> Enum.sort_by(
        &{if(&1.turn_up, do: &1.time, else: &1.scheduled), &1.time, &1.destination || ""}
      )

    %{
      departures: Enum.take(departures, limit),
      more: length(departures) > limit,
      timezone: timezone(stops),
      live: live_status(results),
      missing:
        Enum.uniq(for %{live: "unavailable", feed: feed} <- results, do: feed.label || feed.name),
      updated_at:
        results |> Enum.map(& &1.updated_at) |> Enum.reject(&is_nil/1) |> Enum.min(fn -> nil end),
      timetable: timetable_status(results),
      now: now
    }
  end

  @doc "Whether riders go by the wait for `line`'s trains, not by its timetable."
  def turn_up?(line), do: line.category in @turn_up_categories

  defp load([]), do: []

  defp load(stop_ids) do
    from(s in Stop,
      join: f in assoc(s, :feed),
      left_join: d in "stop_departures",
      on: d.stop_id == s.id,
      where: s.id in ^stop_ids,
      select: {s, f, d.departures}
    )
    |> Repo.all()
  end

  # -- one agency's stops -------------------------------------------------------------

  defp feed_departures(feed, stops, now, limit) do
    if Tfl.feed?(feed),
      do: tfl_departures(feed, stops),
      else: timetable_departures(feed, stops, now, limit)
  end

  defp tfl_departures(feed, stops) do
    results = Enum.map(stops, fn {stop, _departures} -> {stop, Tfl.arrivals(stop.stop_id)} end)
    fetched = for {stop, {:ok, arrivals, at}} <- results, do: {stop, arrivals, at}

    departures =
      for {stop, arrivals, _at} <- fetched, arrival <- arrivals do
        %{
          time: arrival.time,
          scheduled: nil,
          delay: nil,
          status: "live",
          destination: arrival.destination,
          platform: arrival.platform,
          line: tfl_line(arrival, stop),
          service: tfl_service(feed, stop, arrival),
          live?: true
        }
      end

    %{
      departures: departures,
      live: if(fetched == [], do: "unavailable", else: "live"),
      updated_at: fetched |> Enum.map(&elem(&1, 2)) |> Enum.min(fn -> nil end),
      timetable: "none"
    }
  end

  # A TfL train's run is built live from TfL (`Transitmaps.Services.Tfl`),
  # so its service names the line, the stop it leaves from (at an
  # interchange, the line's own station within it), where the train is
  # going and which train it is (the DLR names none). A train with no line
  # or destination has no run to show.
  defp tfl_service(feed, stop, %{line_id: line_id, destination_id: destination_id} = arrival)
       when is_binary(line_id) and is_binary(destination_id) do
    date =
      arrival.time
      |> DateTime.from_unix!()
      |> DateTime.shift_zone!(valid_timezone(feed.timezone))
      |> DateTime.to_date()

    %{
      feed: feed.id,
      trip:
        Enum.join(
          [
            "tfl",
            line_id,
            arrival.stop_id || stop.stop_id,
            destination_id,
            arrival.vehicle_id || ""
          ],
          ":"
        ),
      date: Date.to_iso8601(date),
      seq: nil,
      at: arrival.time
    }
  end

  defp tfl_service(_feed, _stop, _arrival), do: nil

  # TfL names the line; the station's own list of lines has its colour.
  defp tfl_line(arrival, stop) do
    name = String.downcase(arrival.line)

    color =
      Enum.find_value(stop.lines, fn line ->
        if String.downcase(line_value(line, :agency) || "") == name or
             String.downcase(line_value(line, :name) || "") == name,
           do: line_value(line, :color)
      end)

    %{
      name: arrival.line,
      agency: "Transport for London",
      category: arrival.category,
      color:
        color || Identity.brand_color(arrival.line, arrival.category) ||
          RouteTypes.default_color(arrival.category)
    }
  end

  defp line_value(line, key), do: Map.get(line, key) || Map.get(line, Atom.to_string(key))

  defp timetable_departures(feed, stops, now, limit) do
    timetables =
      for {_stop, departures} <- stops, departures != nil, do: Timetable.unpack(departures)

    if timetables == [] or feed.timetable_from == nil do
      %{departures: [], live: "none", updated_at: nil, timetable: "none"}
    else
      since = if Realtime.sources(feed) == [], do: now, else: now - @late_window

      {due, to_come} =
        feed
        |> scheduled(timetables, since, now, limit)
        |> Enum.split_with(&(&1.scheduled < now))

      # A few spare cover early running and two agencies listing one train.
      {next, later} = to_come |> Enum.sort_by(& &1.scheduled) |> Enum.split(limit + 5)
      shown = with_live(feed, due ++ next)

      %{
        shown
        | departures: shown.departures ++ overtaking(feed, later, shown, now, limit),
          timetable: if(expired?(feed, now), do: "expired", else: "ok")
      }
    end
  end

  # When the trains on the board run late, others can leave before them: those
  # of `later` due before the last of them leaves, or so soon after that they
  # could be early.
  defp overtaking(feed, [_ | _] = later, %{live: "live", departures: departures}, now, limit) do
    leaving = for %{time: time} <- departures, time >= now, do: time
    last = leaving |> Enum.sort() |> Enum.take(limit) |> List.last(now)
    with_live(feed, Enum.take_while(later, &(&1.scheduled <= last + @early_window))).departures
  end

  defp overtaking(_feed, _later, _shown, _now, _limit), do: []

  # `departures` as the board has them, with their live times.
  defp with_live(feed, departures) do
    departures = named(departures)

    {departures, live, updated_at} =
      case Realtime.updates(feed, Enum.map(departures, & &1.trip_id)) do
        {:ok, updates, at} -> {Enum.map(departures, &apply_live(&1, updates)), "live", at}
        :none -> {Enum.map(departures, &no_live/1), "none", nil}
        :unavailable -> {Enum.map(departures, &no_live/1), "unavailable", nil}
      end

    %{departures: departures, live: live, updated_at: updated_at, timetable: "none"}
  end

  # The timetable's departures from `since`, today's and tomorrow's (and
  # those of the days before that are still on their way), reading on up to a
  # week ahead for a quiet station with fewer than `limit` to come.
  defp scheduled(feed, timetables, since, now, limit) do
    timezone = valid_timezone(feed.timezone)
    today = now |> DateTime.from_unix!() |> DateTime.shift_zone!(timezone) |> DateTime.to_date()

    # Chicago's train to California calls at Reno two days after it left. An
    # hour more is for the night the clocks go forward.
    latest = timetables |> Enum.map(&Timetable.latest/1) |> Enum.max()
    days_ago = max(1, div(latest + @late_window + 3600, 24 * 3600))

    soon =
      read_days(
        feed,
        timetables,
        timezone,
        Date.range(Date.add(today, -days_ago), Date.add(today, 1)),
        since
      )

    if Enum.count(soon, &(&1.scheduled >= now)) > limit,
      do: soon,
      else:
        soon ++
          read_days(
            feed,
            timetables,
            timezone,
            Date.range(Date.add(today, 2), Date.add(today, 7)),
            since
          )
  end

  defp read_days(feed, timetables, timezone, dates, since) do
    for date <- dates,
        day = Date.diff(date, feed.timetable_from),
        base = service_day_start(date, timezone),
        timetable <- timetables,
        {seconds, {trip_id, line, destination}, seq, stop_id, platform} <-
          Timetable.departures(timetable, day),
        base + seconds >= since do
      %{
        scheduled: base + seconds,
        date: date,
        trip_id: trip_id,
        seq: seq,
        stop_id: stop_id,
        destination: destination,
        platform: platform,
        line: line,
        service: service(feed, trip_id, date, seq, base + seconds)
      }
    end
  end

  # Lines and destinations as the board shows them. A busy station's trains
  # share a few of each, and naming one costs far more than reading a train.
  defp named(departures) do
    lines = named(departures, & &1.line, &present_line/1)
    destinations = named(departures, & &1.destination, &StationNames.display/1)

    Enum.map(
      departures,
      &%{&1 | line: lines[&1.line], destination: destinations[&1.destination]}
    )
  end

  defp named(departures, of, name),
    do: departures |> Enum.map(of) |> Enum.uniq() |> Map.new(&{&1, name.(&1)})

  # What opens the trip's whole run (`Transitmaps.Services`): which trip, on
  # which day, and when it leaves here, which places a trip run at a
  # frequency. Feeds imported before trips were kept have none.
  defp service(%{trip_buckets: nil}, _trip_id, _date, _seq, _scheduled), do: nil

  defp service(feed, trip_id, date, seq, scheduled),
    do: %{feed: feed.id, trip: trip_id, date: Date.to_iso8601(date), seq: seq, at: scheduled}

  @doc """
  When service day `date` starts in `timezone`, as Unix time: noon minus
  12 hours, the time a timetable's seconds count from.
  """
  def service_day_start(date, timezone) do
    case DateTime.new(date, ~T[12:00:00], timezone) do
      {:ok, noon} -> DateTime.to_unix(noon) - 12 * 3600
      {:ambiguous, noon, _later} -> DateTime.to_unix(noon) - 12 * 3600
      {:gap, _before, noon} -> DateTime.to_unix(noon) - 12 * 3600
      {:error, _reason} -> date |> DateTime.new!(~T[00:00:00]) |> DateTime.to_unix()
    end
  end

  defp expired?(feed, now) do
    timezone = valid_timezone(feed.timezone)
    today = now |> DateTime.from_unix!() |> DateTime.shift_zone!(timezone) |> DateTime.to_date()
    Date.diff(today, feed.timetable_from) >= Timetable.days() - 1
  end

  @doc """
  A route as a departure board names it (`Identity.route_label/1`). Colours
  follow the lines the map draws.
  """
  def present_line(line) do
    agency = line.agency_name
    category = line.category

    %{
      name: Identity.route_label(line),
      agency: agency,
      category: category,
      color:
        Identity.brand_color(agency, category) || line.color || RouteTypes.default_color(category)
    }
  end

  # -- live times -------------------------------------------------------------------

  defp no_live(departure) do
    departure
    |> Map.merge(%{time: departure.scheduled, delay: nil, status: "scheduled", live?: false})
    |> finish()
  end

  defp apply_live(departure, updates) do
    update = Live.update_for(updates, departure.trip_id, departure.date)

    case Live.delay(update, departure) do
      :cancelled ->
        departure
        |> Map.merge(%{time: departure.scheduled, delay: nil, status: "cancelled", live?: true})
        |> finish()

      {:delay, delay} ->
        departure
        |> Map.merge(%{
          time: departure.scheduled + delay,
          delay: delay,
          status: Live.status(delay),
          live?: true
        })
        |> finish()

      nil ->
        no_live(departure)
    end
  end

  defp finish(departure), do: Map.drop(departure, [:date, :trip_id, :seq, :stop_id])

  # -- merging agencies ---------------------------------------------------------------

  # A station two agencies list (King's Cross in National Rail's timetable
  # and in TfL's live arrivals, or one train in two feeds) shows each train
  # once: a line with live arrivals drops its timetable copies, one train in
  # two agencies' timetables is joined, and the same line to the same place at
  # the same time is one departure.
  defp drop_doubles(departures) do
    live_lines =
      for %{status: "live", line: line} <- departures,
          into: MapSet.new(),
          do: String.downcase(line.name)

    departures
    |> Enum.reject(fn departure ->
      departure.status != "live" and
        (MapSet.member?(live_lines, String.downcase(departure.line.name || "")) or
           MapSet.member?(live_lines, String.downcase(departure.line.agency || "")))
    end)
    |> join_feeds()
    |> Enum.group_by(&{&1.scheduled || &1.time, &1.line.name, &1.destination})
    |> Enum.flat_map(fn {_alike, departures} -> drop_repeats(departures) end)
    |> Enum.map(&Map.drop(&1, [:live?, :feed]))
  end

  # A line's trains to one place at one time are one train said twice, or two
  # coupled from here on, unless they get there at different times: a fast
  # train and a slow one can leave together.
  defp drop_repeats([_departure] = departures), do: departures

  defp drop_repeats(departures) do
    departures
    |> Enum.map(&{arrival(&1.service), &1})
    # Without a timetable (nil, last) a train can't be told from the others.
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce([], fn
      {at, departure}, [{first, together} | groups] when at == nil or at - first <= @same_run ->
        [{first, [departure | together]} | groups]

      {at, departure}, groups ->
        [{at, [departure]} | groups]
    end)
    |> Enum.map(fn {_arrival, together} -> Enum.min_by(together, &preference/1) end)
  end

  defp arrival(nil), do: nil

  defp arrival(service) do
    with {_from, to} <- Services.ends(service), do: to
  end

  # Two agencies' feeds can each list one train under their own names for it
  # ("NS International" and "Eurostar"). It is one train when both are
  # rail-family, due in the same minute, one destination says the other, and
  # their runs start and end together; anything less sure stays as two.
  defp join_feeds(departures) do
    {trains, rest} =
      Enum.split_with(departures, &(&1.scheduled != nil and &1.line.category in @rail_family))

    joined =
      trains
      |> Enum.group_by(&div(&1.scheduled, 60))
      |> Enum.flat_map(fn {_minute, due} -> join_minute(due) end)

    joined ++ rest
  end

  # One minute's trains. Most minutes are one feed's, with nothing to join.
  defp join_minute(departures) do
    if match?([_], Enum.uniq_by(departures, & &1.feed.id)) do
      departures
    else
      departures
      |> Enum.sort_by(&preference/1)
      |> Enum.reduce([], fn departure, kept ->
        case Enum.find_index(kept, &same_train?(&1, departure)) do
          nil -> kept ++ [Map.put(departure, :feed_ids, [departure.feed.id])]
          index -> List.update_at(kept, index, &join(&1, departure))
        end
      end)
      |> Enum.map(&Map.delete(&1, :feed_ids))
    end
  end

  # Which copy of a train to keep, the lowest first: one with a live time,
  # from the operator's own feed, with a run to open, with a platform.
  defp preference(departure) do
    {not departure.live?, not own_feed?(departure), departure.service == nil,
     departure.platform == nil}
  end

  defp own_feed?(%{feed: %{label: label}, line: %{agency: agency}})
       when is_binary(label) and is_binary(agency) and agency != "",
       do: String.contains?(Search.fold(label), Search.fold(agency))

  defp own_feed?(_departure), do: false

  # A feed already in a train has said it once: its other train to the same
  # place that minute is another train.
  defp same_train?(
         %{destination: a, feed_ids: feed_ids} = kept,
         %{destination: b, feed: feed} = departure
       )
       when is_binary(a) and is_binary(b) do
    feed.id not in feed_ids and
      (StationNames.same?(a, b) or StationNames.covers?(a, b) or StationNames.covers?(b, a)) and
      same_run?(kept.service, departure.service)
  end

  defp same_train?(_kept, _departure), do: false

  # Amtrak's and NJ Transit's trains can leave Newark for New York in the
  # same minute, but only one train is at its first and at its last stop at
  # one time in both timetables, give or take the few minutes they differ by.
  defp same_run?(%{} = a, %{} = b) do
    with {start_a, end_a} <- Services.ends(a),
         {start_b, end_b} <- Services.ends(b) do
      abs(start_a - start_b) <= @same_run and abs(end_a - end_b) <= @same_run
    else
      nil -> false
    end
  end

  defp same_run?(_a, _b), do: false

  defp join(kept, departure) do
    %{
      kept
      | platform: kept.platform || departure.platform,
        service: kept.service || departure.service,
        feed_ids: [departure.feed.id | kept.feed_ids]
    }
  end

  defp live_status(results) do
    statuses = Enum.map(results, & &1.live)

    cond do
      "live" in statuses -> "live"
      "unavailable" in statuses -> "unavailable"
      true -> "none"
    end
  end

  defp timetable_status(results) do
    statuses = Enum.map(results, & &1.timetable)

    cond do
      "ok" in statuses -> "ok"
      "expired" in statuses -> "expired"
      true -> "none"
    end
  end

  defp timezone(stops) do
    stops
    |> Enum.map(fn {stop, feed, _departures} ->
      valid_timezone(stop.timezone || feed.timezone)
    end)
    |> Enum.frequencies()
    |> Enum.max_by(&elem(&1, 1), fn -> {"Etc/UTC", 0} end)
    |> elem(0)
  end

  @doc "`timezone` when it is one, or UTC."
  def valid_timezone(nil), do: "Etc/UTC"

  def valid_timezone(timezone) do
    case DateTime.shift_zone(DateTime.utc_now(), timezone) do
      {:ok, _} -> timezone
      {:error, _} -> "Etc/UTC"
    end
  end
end
