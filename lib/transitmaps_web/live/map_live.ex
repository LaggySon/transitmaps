defmodule TransitmapsWeb.MapLive do
  use TransitmapsWeb, :live_view

  alias Transitmaps.{Agencies, Britain, Catalog, Cities, Finder, Geometry, Lines}
  alias Transitmaps.Gtfs.RouteTypes

  # A mode's name depends on where the map is (see mode_name/2), so the
  # groups only list the modes and what each one is.
  @mode_groups [
    {"rail", "Rail",
     [
       {"metro", "Underground and subway"},
       {"tram", "Light rail and streetcar"},
       {"rail", "Regional and commuter rail"},
       {"intercity", "Long-distance and high-speed"}
     ]},
    {"road", "Road",
     [
       {"bus", "Local bus services"},
       {"coach", "Intercity road services"}
     ]},
    {"water", "Water",
     [
       {"ferry", "Passenger boat services"}
     ]}
  ]

  # Points of interest come from the basemap's own `poi` vector layer, so a
  # group only needs an identity here: the sidebar renders the label and the map
  # hook paints a pin for it. Which OSM classes belong to a group is a rendering
  # concern and lives in `assets/js/map_places.js`. Every pin is drawn in one
  # colour, since the glyph already says what a place is.
  @place_groups [
    {"food", "Food & drink"},
    {"shopping", "Shopping"},
    {"culture", "Culture"},
    {"outdoors", "Outdoors"},
    {"essentials", "Essentials"}
  ]

  @default_enabled ~w(metro tram rail intercity ferry)
  @default_details ~w(labels lines stops)
  @details ~w(labels lines stops)
  @place_ids for {id, _label} <- @place_groups, do: id
  @mode_ids for {_group, _label, modes} <- @mode_groups, {id, _description} <- modes, do: id
  @visual_counts %{
    "metro" => 62,
    "tram" => 18,
    "rail" => 2_256,
    "intercity" => 48,
    "bus" => 981,
    "coach" => 16,
    "ferry" => 9
  }
  @visual_testing Mix.env() in [:dev, :test]

  # No name is longer; the server searches no more than this of what it is sent.
  @max_query 100

  # The visual suite mocks the GeoJSON API, so it draws one stand-in agency
  # covering the opening view instead of whatever the dev database holds.
  @visual_feeds [
    %{
      id: 1,
      label: "Fixture Rail",
      catalog_id: nil,
      bounds: [[-8.8, 49.7], [2.1, 59.2]],
      counts: @visual_counts,
      drawn: Map.keys(@visual_counts)
    }
  ]

  @impl true
  def mount(params, _session, socket) do
    visual_test? = params["visual_test"] == "1" and @visual_testing

    if connected?(socket) and not visual_test? do
      Agencies.subscribe()
      Finder.subscribe()
    end

    feeds = if visual_test?, do: @visual_feeds, else: Agencies.list_feeds()
    packages = Agencies.packages()

    package_imports =
      if visual_test?,
        do: %{},
        else: Agencies.imports(Enum.flat_map(packages, & &1.catalog_ids))

    filters = filter_params(params)

    {:ok,
     socket
     |> assign_title(params)
     |> assign(:visual_test?, visual_test?)
     |> assign(:menu_open?, false)
     |> assign(filters)
     |> assign(:search_form, search_form(""))
     |> assign(:search_open?, false)
     # The last thing the box was used for was taking a result.
     |> assign(:picked?, false)
     |> assign(:results, %{groups: [], close?: false})
     |> assign(:nearby, %{stations: {0, []}})
     |> assign(:packages, packages)
     |> assign(:packages_open?, false)
     |> assign(:imports, package_imports)
     # What this visitor has asked to download, newest first.
     |> assign(:requests, [])
     # What the confirmation dialog is about, while it is open.
     |> assign(:adding, nil)
     # Nothing is in view until the map says what it shows.
     |> assign(:view, nil)
     |> assign(:view_known?, false)
     |> assign_feeds(feeds, [])}
  end

  # LiveView calls this on Back and Forward; the map reads the address itself.
  @impl true
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # The filters of an address gone back to, or the ones this map has after a
  # reconnect. Where they differ, the map hears of it as from the switches, and
  # the address, which already says so, isn't written.
  @impl true
  def handle_event("restore-filters", %{"query" => query}, socket) when is_binary(query) do
    filters = query |> String.trim_leading("?") |> URI.decode_query() |> filter_params()

    socket =
      Enum.reduce(filters, socket, fn {key, value}, socket ->
        if socket.assigns[key] == value,
          do: socket,
          else: socket |> assign(key, value) |> tell_map(key, value)
      end)

    {:noreply, socket}
  end

  # Where a line named by the address is, when the map doesn't have it in view.
  # One that is switched off, or whose agency is hidden, isn't drawn anywhere.
  def handle_event("line-bounds", line, socket) do
    %{enabled: enabled, hidden: hidden} = socket.assigns
    found = find_line(line["category"], line["name"], line)

    drawn? =
      found != nil and MapSet.member?(enabled, found.category) and
        not MapSet.member?(hidden, found.feed_id)

    {:reply, %{bounds: if(drawn?, do: Lines.bounds(found))}, socket}
  end

  def handle_event("toggle", %{"cat" => cat}, socket) when is_binary(cat) do
    enabled = toggle_member(socket.assigns.enabled, cat)
    {:noreply, put_enabled(socket, enabled)}
  end

  def handle_event("toggle-group", %{"group" => group}, socket) do
    cats = group_categories(group, socket.assigns.counts)
    enabled = socket.assigns.enabled

    enabled =
      if cats != [] and Enum.all?(cats, &MapSet.member?(enabled, &1)) do
        Enum.reduce(cats, enabled, &MapSet.delete(&2, &1))
      else
        Enum.reduce(cats, enabled, &MapSet.put(&2, &1))
      end

    {:noreply, put_enabled(socket, enabled)}
  end

  def handle_event("toggle-place", %{"place" => place}, socket) when place in @place_ids do
    {:noreply, put_places(socket, toggle_member(socket.assigns.places, place))}
  end

  def handle_event("toggle-place-group", _params, socket) do
    places = socket.assigns.places

    places = if all_places_enabled?(places), do: MapSet.new(), else: MapSet.new(@place_ids)

    {:noreply, put_places(socket, places)}
  end

  def handle_event("toggle-detail", %{"detail" => detail}, socket) when detail in @details do
    details = toggle_member(socket.assigns.details, detail)

    {:noreply,
     socket
     |> assign(:details, details)
     |> push_event("details-changed", %{enabled: MapSet.to_list(details)})
     |> push_url_state()}
  end

  # The map reports which agencies overlap what is on screen; the menu's
  # mode counts and agency list follow it, and so does an empty search box.
  def handle_event("view", %{"feeds" => feed_ids} = params, socket) when is_list(feed_ids) do
    view = view_param(params["bounds"])
    moved? = view != socket.assigns.view

    socket =
      socket
      |> assign(:view, view)
      |> assign(:view_known?, true)
      |> assign_feeds(socket.assigns.feeds, feed_ids)

    {:noreply, if(moved?, do: look_around(socket), else: socket)}
  end

  def handle_event("open-search", _params, socket), do: {:noreply, open_search(socket)}

  # The field's text comes along, as it may not have been searched for yet:
  # when it is, it is no change that would open the results again.
  def handle_event("close-search", %{"search" => %{"query" => query}}, socket) do
    {:noreply, assign(socket, search_form: search_form(query), search_open?: false)}
  end

  # A closed box opens when its text changes to something, so that clearing
  # the field or leaving it doesn't bring the results back. Neither does text
  # that was still on its way when a result was taken.
  def handle_event("search", %{"search" => %{"query" => query}}, socket) do
    %{search_form: old, search_open?: open?, picked?: picked?} = socket.assigns
    form = search_form(query)
    typed? = form[:query].value not in ["", old[:query].value]

    socket = assign(socket, :search_form, form)

    {:noreply, if(open? or (typed? and not picked?), do: open_search(socket), else: socket)}
  end

  # After a lost connection the field still has its text, which is no reason
  # to open the results.
  def handle_event("recover-search", %{"search" => %{"query" => query}}, socket) do
    {:noreply, assign(socket, :search_form, search_form(query))}
  end

  # Enter before an option is chosen takes the first result of exactly what
  # was submitted, which may not have been searched for yet.
  def handle_event("search-first", %{"search" => %{"query" => query}}, socket) do
    socket = socket |> assign(:search_form, search_form(query)) |> open_search()

    case query(socket.assigns) != "" && shown(socket.assigns) do
      [result | _] -> {:noreply, pick(socket, result)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("clear-search", _params, socket) do
    {:noreply, socket |> assign(:search_form, search_form("")) |> open_search()}
  end

  def handle_event("pick", %{"key" => key}, socket) do
    case Enum.find(shown(socket.assigns), &(&1.key == key)) do
      nil -> {:noreply, socket}
      result -> {:noreply, pick(socket, result)}
    end
  end

  def handle_event("toggle-packages", _params, socket) do
    {:noreply, update(socket, :packages_open?, &(!&1))}
  end

  def handle_event("show-package", %{"id" => package_id}, socket) do
    {:noreply, socket |> assign(:menu_open?, false) |> fly_to_package(package_id)}
  end

  def handle_event("ask-package", %{"id" => package_id}, socket) do
    {:noreply, ask(socket, :package, package_id)}
  end

  def handle_event("cancel-add", _params, socket) do
    {:noreply, assign(socket, :adding, nil)}
  end

  # The only thing that queues a download, and only of what the dialog offers.
  def handle_event("confirm-add", _params, %{assigns: %{adding: %{} = adding}} = socket) do
    %{feeds: feeds, imports: imports} = socket.assigns

    case request(adding, wanted(adding.catalog_ids, feeds, imports)) do
      {:ok, feed_imports} ->
        imports = Map.new(feed_imports, &{&1.catalog_id, &1})

        {:noreply,
         socket
         |> update(:imports, &Map.merge(&1, imports))
         |> update(:requests, &remember(&1, adding))
         |> assign(:adding, nil)}

      {:error, reason} ->
        error = request_error(adding.kind, reason)
        {:noreply, assign(socket, :adding, %{adding | error: error})}
    end
  end

  def handle_event("confirm-add", _params, socket), do: {:noreply, socket}

  def handle_event("dismiss-download", %{"key" => key}, socket) do
    {:noreply, update(socket, :requests, &Enum.reject(&1, fn r -> r.key == key end))}
  end

  def handle_event("show-download", %{"key" => key}, socket) do
    case Enum.find(socket.assigns.requests, &(&1.key == key)) do
      nil -> {:noreply, socket}
      request -> {:noreply, show_download(socket, request)}
    end
  end

  def handle_event("retry-download", %{"key" => key}, socket) do
    case Enum.find(socket.assigns.requests, &(&1.key == key)) do
      nil -> {:noreply, socket}
      request -> {:noreply, ask(socket, request.kind, request.id)}
    end
  end

  # Hiding is this visitor's own choice; the agency stays downloaded.
  def handle_event("toggle-agency", %{"id" => id}, socket) do
    case Integer.parse(id) do
      {feed_id, ""} ->
        hidden = toggle_member(socket.assigns.hidden, feed_id)

        {:noreply, put_hidden(socket, hidden)}

      _ ->
        {:noreply, socket}
    end
  end

  # Every switch back to its default, every agency shown again. The menu stays
  # open, and the Filters button takes the focus from the Reset row that goes.
  def handle_event("reset-filters", _params, socket) do
    {:noreply,
     socket
     |> put_enabled(MapSet.new(@default_enabled))
     |> assign(:details, MapSet.new(@default_details))
     |> push_event("details-changed", %{enabled: @default_details})
     |> put_places(MapSet.new(@place_ids))
     |> put_hidden(MapSet.new())}
  end

  def handle_event("show-transit", _params, socket), do: {:noreply, show_transit(socket)}

  # From the empty-view prompt: an empty box, with what is near the view.
  def handle_event("search-here", _params, socket) do
    {:noreply,
     socket
     |> assign(:search_form, search_form(""))
     |> open_search()
     |> push_event("focus-search", %{})}
  end

  def handle_event("toggle-menu", _params, socket) do
    open? = not socket.assigns.menu_open?

    {:noreply,
     socket
     |> assign(:menu_open?, open?)
     |> update(:search_open?, &(&1 and not open?))}
  end

  def handle_event("close-menu", _params, socket) do
    {:noreply, assign(socket, :menu_open?, false)}
  end

  def handle_event("close-panels", _params, socket) do
    {:noreply, assign(socket, menu_open?: false, search_open?: false)}
  end

  @impl true
  def handle_info({:import_updated, feed_import}, socket) do
    {:noreply, update(socket, :imports, &Map.put(&1, feed_import.catalog_id, feed_import))}
  end

  # An agency finished downloading (or was replaced). Every map picks up the
  # new index, and an open search says so; no map moves.
  def handle_info(:feeds_changed, socket) do
    feeds = Agencies.list_feeds()

    socket =
      socket
      |> assign_feeds(feeds, socket.assigns.in_view)
      |> push_event("feeds-changed", %{feeds: map_feeds(feeds)})

    {:noreply, if(socket.assigns.search_open?, do: open_search(socket), else: socket)}
  end

  # The lists that search looks through follow a moment after an agency.
  def handle_info(:search_lists_changed, socket) do
    {:noreply, if(socket.assigns.search_open?, do: open_search(socket), else: socket)}
  end

  # -- the search box ------------------------------------------------------------

  defp search_form(query),
    do: to_form(%{"query" => String.slice(query, 0, @max_query)}, as: :search)

  defp max_query, do: @max_query

  defp query(assigns), do: String.trim(assigns.search_form[:query].value)

  # Opens the results (and closes Filters), with what the box's text finds.
  defp open_search(socket) do
    socket = assign(socket, menu_open?: false, search_open?: true, picked?: false)

    case query(socket.assigns) do
      "" ->
        look_around(socket)

      query ->
        found =
          Finder.search(query, %{
            view: socket.assigns.view,
            feeds: socket.assigns.feeds,
            packages: socket.assigns.packages
          })

        socket
        |> assign(:results, found)
        |> load_imports(Enum.flat_map(found.groups, & &1.results))
    end
  end

  # What an open, empty box lists. Nothing is worked out until the map has
  # said what it shows.
  defp look_around(socket) do
    %{search_open?: open?, view: view, feeds: feeds} = socket.assigns

    if open? and view != nil and query(socket.assigns) == "" do
      nearby =
        Finder.nearby(
          %{view: view, feeds: feeds},
          MapSet.to_list(socket.assigns.enabled),
          socket.assigns.hidden
        )

      socket
      |> assign(:nearby, nearby)
      |> load_imports(Map.get(nearby, :agencies, []))
    else
      socket
    end
  end

  defp load_imports(socket, results) do
    case for %{kind: :agency, entry: entry} <- results, do: entry.id do
      [] -> socket
      ids -> update(socket, :imports, &Map.merge(&1, Agencies.imports(ids)))
    end
  end

  # The results on show, in the order they are listed.
  defp shown(assigns) do
    if query(assigns) == "" do
      {_count, stations} = assigns.nearby.stations
      stations ++ Map.get(assigns.nearby, :agencies, [])
    else
      Enum.flat_map(assigns.results.groups, & &1.results)
    end
  end

  # How a result that can be downloaded stands.
  defp standing(%{kind: :agency, entry: entry}, feeds, imports) do
    cond do
      feed = result_feed(entry, feeds) -> {:on_map, feed}
      in_flight?(imports[entry.id]) -> {:downloading, imports[entry.id]}
      match?(%{status: "failed"}, imports[entry.id]) -> {:failed, imports[entry.id]}
      true -> :add
    end
  end

  defp standing(%{kind: :package, entry: package}, feeds, imports) do
    case package_progress(package, feeds, imports) do
      %{pending: pending} = progress when pending > 0 -> {:downloading, progress}
      %{ready: 0, failed: failed, total: failed} when failed > 0 -> {:failed, nil}
      %{ready: ready, failed: failed, total: total} when ready + failed == total -> {:on_map, nil}
      _ -> :add
    end
  end

  defp standing(_result, _feeds, _imports), do: nil

  # A picked result closes the panel and takes the map there, or asks before
  # downloading it.
  defp pick(socket, %{kind: :city, entry: city}) do
    socket |> picked() |> push_event("fly-to", %{bounds: Cities.bounds(city)})
  end

  defp pick(socket, %{kind: :station, entry: station}) do
    socket
    |> picked()
    |> reveal(station.served)
    |> push_event("show-station", %{
      lng: station.lon,
      lat: station.lat,
      name: station.stop_name,
      title: station.name
    })
  end

  defp pick(socket, %{kind: :line, entry: line}) do
    socket = socket |> picked() |> reveal([{line.feed_id, line.category}])

    case Lines.bounds(line) do
      nil ->
        socket

      bounds ->
        line = Map.take(line, [:name, :agency, :category, :color])
        push_event(socket, "show-line", Map.put(line, :bounds, bounds))
    end
  end

  defp pick(socket, %{kind: kind, entry: entry} = result) do
    case standing(result, socket.assigns.feeds, socket.assigns.imports) do
      {:downloading, _} -> socket
      {:on_map, feed} when kind == :agency -> show_feeds(picked(socket), [feed], feed.bounds)
      {:on_map, _} -> show_package(picked(socket), entry)
      _ -> socket |> picked() |> ask(kind, entry.id)
    end
  end

  defp picked(socket) do
    socket |> assign(search_open?: false, picked?: true) |> push_event("search-picked", %{})
  end

  # What was picked has to be visible. `served` says which agency runs which
  # mode there, as `{feed_id, category}`: agencies that are all hidden are
  # shown again, and when those on show run no mode that is on, their modes
  # are switched on.
  defp reveal(socket, served) do
    %{enabled: enabled, hidden: hidden} = socket.assigns
    served = Enum.filter(served, fn {_feed_id, category} -> category in @mode_ids end)

    {socket, shown} =
      case Enum.reject(served, fn {feed_id, _category} -> MapSet.member?(hidden, feed_id) end) do
        [] when served != [] ->
          {put_hidden(socket, MapSet.reject(hidden, &List.keymember?(served, &1, 0))), served}

        shown ->
          {socket, shown}
      end

    modes = MapSet.new(shown, &elem(&1, 1))

    if modes == MapSet.new() or not MapSet.disjoint?(modes, enabled),
      do: socket,
      else: put_enabled(socket, MapSet.union(enabled, modes))
  end

  defp show_feeds(socket, feeds, bounds) do
    socket =
      reveal(
        socket,
        for(feed <- feeds, category <- feed.drawn, do: {feed.id, category})
      )

    # A catalog agency may say nothing about where it is.
    if bounds, do: push_event(socket, "fly-to", %{bounds: bounds}), else: socket
  end

  defp show_package(socket, package) do
    members = Enum.filter(socket.assigns.feeds, &(&1.catalog_id in package.catalog_ids))
    show_feeds(socket, members, package.bounds)
  end

  # -- adding agencies -----------------------------------------------------------

  # Opens the dialog that says what would be downloaded.
  defp ask(socket, :agency, catalog_id) do
    case Catalog.get(catalog_id) do
      nil ->
        socket

      entry ->
        socket
        |> update(:imports, &Map.merge(&1, Agencies.imports([catalog_id])))
        |> assign(:adding, %{
          kind: :agency,
          id: catalog_id,
          label: entry.label,
          place: entry.place,
          catalog_ids: [catalog_id],
          error: nil
        })
    end
  end

  defp ask(socket, :package, package_id) do
    case Enum.find(socket.assigns.packages, &(&1.id == package_id)) do
      nil ->
        socket

      package ->
        assign(socket, :adding, %{
          kind: :package,
          id: package_id,
          label: package.label,
          place: package.label,
          members: for(id <- package.catalog_ids, do: {id, Catalog.get(id).label}),
          catalog_ids: package.catalog_ids,
          error: nil
        })
    end
  end

  # Those that are neither on the map nor on their way there.
  defp wanted(catalog_ids, feeds, imports) do
    on_map = MapSet.new(feeds, & &1.catalog_id)
    Enum.reject(catalog_ids, &(MapSet.member?(on_map, &1) or in_flight?(imports[&1])))
  end

  # Another visitor may have added it while the dialog was open.
  defp request(_adding, []), do: {:error, :nothing_left}

  defp request(%{kind: :agency, id: id}, _wanted) do
    with {:ok, feed_import} <- Agencies.request(id), do: {:ok, [feed_import]}
  end

  defp request(%{kind: :package, id: id}, wanted), do: Agencies.request_package(id, wanted)

  defp request_error(_kind, :busy), do: "The download queue is full. Try again in a few minutes."

  defp request_error(_kind, reason) when reason in [:on_map, :nothing_left],
    do: "Another visitor has just added it."

  defp request_error(:agency, _reason), do: "This agency cannot be downloaded."
  defp request_error(:package, _reason), do: "This pack cannot be downloaded."

  # Asking again for the same thing replaces what was said about it.
  defp remember(requests, adding) do
    request =
      adding
      |> Map.take([:kind, :id, :label, :catalog_ids])
      |> Map.put(:key, "#{adding.kind}-#{adding.id}")

    [request | Enum.reject(requests, &(&1.key == request.key))]
  end

  defp show_download(socket, %{kind: :package, id: id}) do
    case Enum.find(socket.assigns.packages, &(&1.id == id)) do
      nil -> socket
      package -> show_package(socket, package)
    end
  end

  defp show_download(socket, %{id: catalog_id}) do
    case Enum.find(socket.assigns.feeds, &(&1.catalog_id == catalog_id)) do
      nil -> socket
      feed -> show_feeds(socket, [feed], feed.bounds)
    end
  end

  defp assign_feeds(socket, feeds, in_view_ids) do
    known = MapSet.new(feeds, & &1.id)
    in_view = Enum.filter(in_view_ids, &MapSet.member?(known, &1))
    in_view_set = MapSet.new(in_view)
    visible = Enum.filter(feeds, &MapSet.member?(in_view_set, &1.id))

    counts =
      Enum.reduce(visible, %{}, fn feed, counts ->
        Map.merge(counts, feed.counts, fn _category, a, b -> a + b end)
      end)

    assign(socket,
      feeds: feeds,
      in_view: in_view,
      visible_feeds: visible,
      counts: counts
    )
  end

  # Packs come grouped by region; the menu heads each group once.
  defp packages_by_region(packages) do
    packages
    |> Enum.chunk_by(& &1.region)
    |> Enum.map(&{hd(&1).region, &1})
  end

  defp fly_to_package(socket, package_id) do
    case Enum.find(socket.assigns.packages, &(&1.id == package_id)) do
      nil -> socket
      package -> push_event(socket, "fly-to", %{bounds: package.bounds})
    end
  end

  # How far a pack's download has got: members on the map, on their way, or
  # turned away (an agency without shapes, say).
  defp package_progress(package, feeds, imports) do
    downloaded = MapSet.new(feeds, & &1.catalog_id)

    Enum.reduce(
      package.catalog_ids,
      %{ready: 0, pending: 0, failed: 0, total: length(package.catalog_ids)},
      fn catalog_id, progress ->
        key =
          cond do
            MapSet.member?(downloaded, catalog_id) -> :ready
            match?(%{status: s} when s in ~w(queued importing), imports[catalog_id]) -> :pending
            match?(%{status: "failed"}, imports[catalog_id]) -> :failed
            true -> nil
          end

        if key, do: Map.update!(progress, key, &(&1 + 1)), else: progress
      end
    )
  end

  defp result_feed(%{feed_id: feed_id}, feeds), do: Enum.find(feeds, &(&1.id == feed_id))
  defp result_feed(entry, feeds), do: Enum.find(feeds, &(&1.catalog_id == entry.id))

  # What the map hook needs to decide which agencies are on screen,
  # and which modes each runs, so it never asks an agency for one it doesn't.
  # `national_rail` tells the map whose rail is National Rail.
  defp map_feeds(feeds) do
    Enum.map(feeds, fn feed ->
      feed
      |> Map.take([:id, :bounds, :counts])
      |> Map.put(:national_rail, Agencies.national_rail?(feed))
    end)
  end

  defp put_enabled(socket, enabled) do
    socket
    |> assign(:enabled, enabled)
    |> push_event("categories-changed", %{enabled: MapSet.to_list(enabled)})
    |> push_url_state()
  end

  defp put_hidden(socket, hidden) do
    socket
    |> assign(:hidden, hidden)
    |> push_event("agencies-hidden", %{hidden: MapSet.to_list(hidden)})
    |> push_url_state()
  end

  # The modes that the agencies in view have lines for.
  defp drawn_modes(feeds) do
    for feed <- feeds, mode <- feed.drawn, uniq: true, do: mode
  end

  # Why the map shows nothing: every agency in view is hidden, or none of the
  # modes they have lines for is switched on. Nothing when there is something
  # to see.
  defp nothing_shown(%{visible_feeds: []}), do: nil

  defp nothing_shown(%{visible_feeds: feeds, hidden: hidden, enabled: enabled}) do
    case Enum.reject(feeds, &MapSet.member?(hidden, &1.id)) do
      [] ->
        :all_hidden

      shown ->
        modes = drawn_modes(shown)
        if modes != [] and not Enum.any?(modes, &MapSet.member?(enabled, &1)), do: :modes_off
    end
  end

  defp nothing_shown_text(:all_hidden), do: "Every agency here is hidden."
  defp nothing_shown_text(:modes_off), do: "Every kind of transit here is switched off."

  # Switches on the modes the agencies in view have lines for, the ones on by
  # default if there are any, and shows every agency in view.
  defp show_transit(socket) do
    %{visible_feeds: feeds, enabled: enabled, hidden: hidden} = socket.assigns
    modes = drawn_modes(feeds)

    wanted =
      case Enum.filter(modes, &(&1 in @default_enabled)) do
        [] -> modes
        on_by_default -> on_by_default
      end

    socket
    |> put_enabled(Enum.into(wanted, enabled))
    |> put_hidden(Enum.reduce(feeds, hidden, &MapSet.delete(&2, &1.id)))
  end

  defp put_places(socket, places) do
    socket
    |> assign(:places, places)
    |> push_event("places-changed", %{enabled: MapSet.to_list(places)})
    |> push_url_state()
  end

  # What the map shows lives in the query string, so a refresh or a shared
  # link keeps it (DESIGN.md section 12.2). Only what differs from the
  # defaults is written, and the map's own view stays in the URL hash.
  defp push_url_state(socket) do
    push_event(socket, "url-state", %{query: url_query(socket.assigns)})
  end

  defp url_query(assigns) do
    lists = [
      {"modes", assigns.enabled, @default_enabled},
      {"details", assigns.details, @default_details},
      {"places", assigns.places, @place_ids}
    ]

    params =
      for {key, set, default} <- lists, set != MapSet.new(default) do
        {key, set |> Enum.sort() |> Enum.join(",")}
      end

    hidden =
      if MapSet.size(assigns.hidden) > 0,
        do: [{"hide", assigns.hidden |> Enum.sort() |> Enum.join(",")}],
        else: []

    Enum.map_join(params ++ hidden, "&", fn {key, value} -> "#{key}=#{value}" end)
  end

  # What the menu's switches are set to, as the address says.
  defp filter_params(params) do
    %{
      enabled: list_param(params["modes"], @mode_ids, @default_enabled),
      details: list_param(params["details"], @details, @default_details),
      places: list_param(params["places"], @place_ids, @place_ids),
      hidden: id_param(params["hide"])
    }
  end

  defp tell_map(socket, :enabled, set),
    do: push_event(socket, "categories-changed", %{enabled: MapSet.to_list(set)})

  defp tell_map(socket, :details, set),
    do: push_event(socket, "details-changed", %{enabled: MapSet.to_list(set)})

  defp tell_map(socket, :places, set),
    do: push_event(socket, "places-changed", %{enabled: MapSet.to_list(set)})

  defp tell_map(socket, :hidden, set),
    do: push_event(socket, "agencies-hidden", %{hidden: MapSet.to_list(set)})

  # The first render's title, so a shared link says what it opens. The address
  # can say anything, so only a name the search knows is printed, as it knows
  # it: a station within a kilometre, or a line.
  defp assign_title(socket, params) do
    case known_name(params) do
      nil ->
        assign(socket, :page_title, "Transit Maps")

      name ->
        socket |> assign(:page_title, name) |> assign(:title_suffix, " · Transit Maps")
    end
  end

  defp known_name(%{"station" => station}) when is_binary(station) do
    with [lat, lng, name] <- String.split(station, ",", parts: 3),
         {lat, ""} when abs(lat) <= 90 <- Float.parse(lat),
         {lng, ""} when abs(lng) <= 180 <- Float.parse(lng) do
      wanted = String.downcase(name)
      {kx, ky} = Geometry.km_scale([lng, lat])

      Enum.find_value(Finder.stations(), fn entry ->
        near? = :math.sqrt(((entry.lon - lng) * kx) ** 2 + ((entry.lat - lat) * ky) ** 2) <= 1

        near? && Enum.find([entry.name, entry.stop_name], &(String.downcase(&1) == wanted))
      end)
    else
      _ -> nil
    end
  end

  defp known_name(%{"line" => line}) when is_binary(line) do
    with [category, agency, name, color] <- String.split(line, "~"),
         %{name: known} <- find_line(category, name, %{"agency" => agency, "color" => color}) do
      known
    else
      _ -> nil
    end
  end

  defp known_name(_params), do: nil

  # A line of that mode and name: of several, the one of the same agency and
  # colour.
  defp find_line(category, name, line) do
    Finder.lines()
    |> Enum.filter(&(&1.category == category and &1.name == name))
    |> Enum.min_by(
      &{(&1.agency || "") != (line["agency"] || ""), &1.color != line["color"]},
      fn -> nil end
    )
  end

  # A comma-separated list from the URL, keeping only the ids it may name.
  # No parameter means the defaults; an empty one means none.
  defp list_param(nil, _allowed, default), do: MapSet.new(default)

  defp list_param(value, allowed, _default) when is_binary(value) do
    value |> String.split(",", trim: true) |> Enum.filter(&(&1 in allowed)) |> MapSet.new()
  end

  defp list_param(_value, _allowed, default), do: MapSet.new(default)

  # The map's view as `[[west, south], [east, north]]`, or nil.
  defp view_param([[west, south], [east, north]])
       when is_number(west) and is_number(south) and is_number(east) and is_number(north),
       do: [[west, south], [east, north]]

  defp view_param(_bounds), do: nil

  defp id_param(value) when is_binary(value) do
    for part <- String.split(value, ",", trim: true),
        {id, ""} <- [Integer.parse(part)],
        into: MapSet.new(),
        do: id
  end

  defp id_param(_value), do: MapSet.new()

  defp toggle_member(set, member) do
    if MapSet.member?(set, member), do: MapSet.delete(set, member), else: MapSet.put(set, member)
  end

  defp mode_groups, do: @mode_groups
  defp place_groups, do: @place_groups

  defp all_places_enabled?(places), do: Enum.all?(@place_ids, &MapSet.member?(places, &1))

  # The live zoom readout is a debugging aid, so it stays out of production but
  # is always on while developing; the visual suite forces it on via a body
  # class so approved screenshots record the zoom they were taken at.
  defp zoom_readout?, do: @visual_testing

  # The hook names each group in the place panel and paints its pin, so the
  # catalogue travels to the client rather than being restated in JavaScript.
  defp place_catalog do
    for {id, label} <- @place_groups, do: %{id: id, label: label}
  end

  defp group_categories(group, counts) do
    case List.keyfind(@mode_groups, group, 0) do
      {_id, _label, modes} ->
        for {cat, _description} <- modes, Map.get(counts, cat, 0) > 0, do: cat

      nil ->
        []
    end
  end

  defp group_all_enabled?(group, counts, enabled) do
    case group_categories(group, counts) do
      [] -> false
      cats -> Enum.all?(cats, &MapSet.member?(enabled, &1))
    end
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, changes: changed_count(assigns), unseen: nothing_shown(assigns))

    ~H"""
    <Layouts.app flash={@flash}>
      <h1 class="ui-sr-only">Transit map</h1>

      <div id="transit-explorer" class="tm-explorer">
        <div
          id="transit-map"
          phx-hook="TransitMap"
          phx-update="ignore"
          phx-mounted={
            JS.ignore_attributes([
              "class",
              "data-map-*",
              "data-focus*",
              "data-transit-ready",
              "data-drawn-lines"
            ])
          }
          data-enabled={Jason.encode!(MapSet.to_list(@enabled))}
          data-details={Jason.encode!(MapSet.to_list(@details))}
          data-places={Jason.encode!(MapSet.to_list(@places))}
          data-place-catalog={Jason.encode!(place_catalog())}
          data-feeds={Jason.encode!(map_feeds(@feeds))}
          data-hidden={Jason.encode!(MapSet.to_list(@hidden))}
          aria-label="Interactive transit map"
          class="tm-map"
        >
          <div class="map-loading tm-loading">
            <div role="status" aria-live="polite" class="ui-panel tm-loading-panel">
              <p data-loading-label class="tm-loading-title">Loading map…</p>
              <p data-loading-detail class="ui-hint">Preparing the basemap</p>
              <div
                data-loading-progress
                role="progressbar"
                aria-label="Transit data loading progress"
                aria-valuemin="0"
                aria-valuemax="100"
                class="ui-progress"
                data-status="progress"
              >
                <div class="ui-progress-fill"></div>
              </div>
            </div>
          </div>
          <section
            data-map-detail
            class="tm-detail"
            role="region"
            aria-labelledby="map-detail-title"
            hidden
          >
            <button
              type="button"
              data-map-detail-close
              class="ui-button ui-button--ghost ui-button--small tm-detail-close"
              aria-label="Close"
            >
              ✕
            </button>
            <div data-map-detail-body class="tm-detail-content"></div>
          </section>
          <div
            data-map-notice
            class="ui-notice tm-map-notice"
            data-status="failure"
            role="alert"
            hidden
          >
            <span data-map-notice-text></span>
            <span class="ui-button-group ui-notice-end">
              <button type="button" data-map-notice-retry class="ui-button ui-button--small">
                Retry
              </button>
              <button
                type="button"
                data-map-notice-dismiss
                class="ui-button ui-button--ghost ui-button--small"
                aria-label="Dismiss"
              >
                ✕
              </button>
            </span>
          </div>
        </div>

        <div
          :if={@view_known? and @visible_feeds == [] and not @menu_open? and not @search_open?}
          id="empty-view"
          class="ui-panel tm-empty-view"
          role="status"
        >
          <p>No transit agencies downloaded here yet.</p>
          <button
            id="empty-view-search"
            type="button"
            phx-click="search-here"
            class="ui-button ui-button--small"
          >
            Find one
          </button>
        </div>

        <div
          :if={@unseen != nil and not @menu_open? and not @search_open?}
          id="nothing-shown"
          class="ui-panel tm-empty-view"
          role="status"
        >
          <p>{nothing_shown_text(@unseen)}</p>
          <%!-- The button goes with the notice, so the focus moves on. --%>
          <button
            id="nothing-shown-show"
            type="button"
            phx-click={JS.push("show-transit") |> JS.focus(to: "#map-menu-button")}
            class="ui-button ui-button--small"
          >
            Show transit
          </button>
        </div>

        <.download_notices requests={@requests} feeds={@feeds} imports={@imports} />

        <%!--
          One column at the map's top-left corner: the search box and the
          Filters button, with the results or the filters below. A click
          anywhere else closes them, and so does Escape.
        --%>
        <div
          id="map-menu-root"
          phx-hook="SearchBox"
          phx-click-away={((@menu_open? or @search_open?) and is_nil(@adding)) && "close-panels"}
          phx-window-keydown={(@menu_open? and is_nil(@adding)) && "close-menu"}
          phx-key="Escape"
          class="tm-side"
        >
          <div class="tm-side-bar">
            <.form
              for={@search_form}
              id="search-form"
              role="search"
              class="tm-search-box"
              phx-change="search"
              phx-submit="search-first"
              phx-auto-recover="recover-search"
            >
              <.input
                field={@search_form[:query]}
                id="search-input"
                type="search"
                label="Search"
                role="combobox"
                aria-expanded={to_string(@search_open?)}
                aria-controls="search-options"
                aria-autocomplete="list"
                aria-keyshortcuts="/"
                placeholder="King's Cross, Paris"
                phx-focus="open-search"
                phx-debounce="150"
                autocomplete="off"
                autocapitalize="none"
                autocorrect="off"
                spellcheck="false"
                enterkeyhint="search"
                maxlength={max_query()}
                class="tm-search"
              />
              <button
                :if={query(assigns) != ""}
                id="search-clear"
                type="button"
                phx-click="clear-search"
                aria-label="Clear the search"
                class="ui-button ui-button--ghost ui-button--small"
              >
                <.icon name="close" />
              </button>
            </.form>
            <button
              id="map-menu-button"
              type="button"
              phx-click="toggle-menu"
              aria-expanded={to_string(@menu_open?)}
              aria-controls="map-menu"
              class="ui-button ui-button--compact tm-on-map"
            >
              Filters
              <span :if={@changes > 0} class="tm-menu-count">
                · {@changes}<span class="ui-sr-only"> changed</span>
              </span>
            </button>
          </div>

          <p id="search-status" class="ui-sr-only" role="status">
            {if @search_open? and query(assigns) != "", do: results_label(length(shown(assigns)))}
          </p>

          <.search_results
            :if={@search_open?}
            text={@search_form[:query].value}
            query={query(assigns)}
            results={@results}
            nearby={@nearby}
            view?={@view != nil}
            feeds={@feeds}
            imports={@imports}
          />

          <section :if={@menu_open?} id="map-menu" aria-label="Map filters" class="tm-menu">
            <div :if={@changes > 0} id="filters-changes" class="tm-changes">
              <span>{changes_label(@changes)}</span>
              <button
                id="filters-reset"
                type="button"
                phx-click={JS.push("reset-filters") |> JS.focus(to: "#map-menu-button")}
                class="ui-button ui-button--small"
              >
                Reset
              </button>
            </div>

            <section
              :for={{group, group_label, modes} <- mode_groups()}
              id={"layers-#{group}"}
              class="tm-menu-section"
              aria-labelledby={"layers-#{group}-title"}
            >
              <h2 id={"layers-#{group}-title"} class="ui-panel-title">
                {group_label}
                <button
                  :if={length(group_categories(group, @counts)) > 1}
                  id={"group-toggle-#{group}"}
                  type="button"
                  phx-click="toggle-group"
                  phx-value-group={group}
                  class="ui-button ui-button--ghost ui-button--small"
                >
                  {if group_all_enabled?(group, @counts, @enabled), do: "Hide all", else: "Show all"}
                </button>
              </h2>
              <ul class="tm-list">
                <li :for={{cat, _description} <- modes}>
                  <.toggle
                    id={"layer-toggle-#{cat}"}
                    on={MapSet.member?(@enabled, cat)}
                    phx-click="toggle"
                    phx-value-cat={cat}
                    disabled={route_count(@counts, cat) == 0}
                    title={
                      route_count(@counts, cat) == 0 &&
                        "No #{mode_name(cat, @view)} routes in view"
                    }
                    label={mode_name(cat, @view)}
                  />
                </li>
              </ul>
            </section>

            <section id="details-menu" class="tm-menu-section" aria-labelledby="details-menu-title">
              <h2 id="details-menu-title" class="ui-panel-title">Map details</h2>
              <ul class="tm-list">
                <li :for={
                  {detail, label} <- [
                    {"labels", "Station names"},
                    {"lines", "Line names"},
                    {"stops", "Stop markers"}
                  ]
                }>
                  <.toggle
                    id={"map-detail-#{detail}"}
                    on={MapSet.member?(@details, detail)}
                    phx-click="toggle-detail"
                    phx-value-detail={detail}
                    label={label}
                  />
                </li>
              </ul>
            </section>

            <section id="places-menu" class="tm-menu-section" aria-labelledby="places-menu-title">
              <h2 id="places-menu-title" class="ui-panel-title">
                Places
                <button
                  id="group-toggle-places"
                  type="button"
                  phx-click="toggle-place-group"
                  class="ui-button ui-button--ghost ui-button--small"
                >
                  {if all_places_enabled?(@places), do: "Hide all", else: "Show all"}
                </button>
              </h2>
              <ul class="tm-list">
                <li :for={{place, label} <- place_groups()}>
                  <.toggle
                    id={"place-toggle-#{place}"}
                    on={MapSet.member?(@places, place)}
                    phx-click="toggle-place"
                    phx-value-place={place}
                    label={label}
                  />
                </li>
              </ul>
              <p class="ui-hint">Places appear from zoom 14 · © OpenStreetMap</p>
            </section>

            <section
              id="agency-menu"
              class="tm-menu-section"
              aria-labelledby="agency-menu-title"
            >
              <h2 id="agency-menu-title" class="ui-panel-title">
                Agencies in view
                <span class="ui-panel-title-aside ui-num">{length(@visible_feeds)}</span>
              </h2>
              <ul :if={@visible_feeds != []} id="agencies-in-view" class="tm-list">
                <li :for={feed <- @visible_feeds}>
                  <.toggle
                    id={"agency-toggle-#{feed.id}"}
                    on={not MapSet.member?(@hidden, feed.id)}
                    phx-click="toggle-agency"
                    phx-value-id={feed.id}
                    label={feed.label}
                  />
                </li>
              </ul>
              <p :if={@visible_feeds == [] and @view_known?} id="agencies-in-view" class="ui-empty">
                No agencies downloaded here yet. Search to add one.
              </p>
              <p :if={not @view_known?} id="agencies-in-view" class="ui-loading" role="status">
                Loading the agencies in view…
              </p>
            </section>

            <section id="packages-menu" class="tm-menu-section" aria-labelledby="packages-menu-title">
              <h2 id="packages-menu-title" class="ui-panel-title">
                <button
                  id="packages-toggle"
                  type="button"
                  phx-click="toggle-packages"
                  aria-expanded={to_string(@packages_open?)}
                  aria-controls="packages"
                  class="tm-disclosure"
                >
                  Regional packs <span class="ui-panel-title-aside">{length(@packages)} regions</span>
                </button>
              </h2>
              <div id="package-menu">
                <div :if={@packages_open?} id="packages">
                  <p class="ui-hint">Every agency of a region in one go.</p>
                  <div
                    :for={{region, packages} <- packages_by_region(@packages)}
                    id={"packages-#{dom_key(region)}"}
                  >
                    <h3 class="ui-label tm-region">{region}</h3>
                    <ul class="tm-list">
                      <.package_row
                        :for={package <- packages}
                        id={"package-#{package.id}"}
                        package={package}
                        progress={package_progress(package, @feeds, @imports)}
                      />
                    </ul>
                  </div>
                </div>
              </div>
            </section>

            <div :if={@feeds == []} id="empty-feed-notice" class="tm-menu-section">
              <div class="ui-notice" data-status="progress" role="status">
                No agencies downloaded yet. Search for one to start drawing routes.
              </div>
            </div>
          </section>
        </div>

        <.add_dialog :if={@adding} adding={@adding} feeds={@feeds} imports={@imports} />

        <div id="map-control-stack" class="tm-controls">
          <div class="tm-control-group" role="group" aria-label="Zoom">
            <button
              id="map-zoom-in"
              type="button"
              phx-click={JS.dispatch("map:zoom-in", to: "#transit-map")}
              aria-label="Zoom in"
              class="ui-button tm-on-map tm-map-button"
            >
              +
            </button>
            <button
              id="map-zoom-out"
              type="button"
              phx-click={JS.dispatch("map:zoom-out", to: "#transit-map")}
              aria-label="Zoom out"
              class="ui-button tm-on-map tm-map-button"
            >
              −
            </button>
          </div>

          <button
            id="map-locate"
            type="button"
            phx-click={JS.dispatch("map:locate", to: "#transit-map")}
            aria-label="Go to my location"
            title="Go to my location"
            class="ui-button tm-on-map tm-map-button"
          >
            <svg
              viewBox="0 0 12 12"
              fill="none"
              stroke="currentColor"
              stroke-width="1.3"
              aria-hidden="true"
              focusable="false"
            >
              <circle cx="6" cy="6" r="3.2" />
              <path d="M6 0.5v2.3M6 9.2v2.3M0.5 6h2.3M9.2 6h2.3" />
            </svg>
          </button>
        </div>

        <div
          id="map-zoom-readout"
          phx-update="ignore"
          class="tm-zoom-readout"
          data-shown={zoom_readout?()}
          aria-hidden="true"
        >
          z5.5
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp agencies_label(1), do: "1 agency"
  defp agencies_label(count), do: "#{format_count(count)} agencies"

  # What the Filters button counts: every switch that is not at its default,
  # whether or not its agency or mode is in view, so a closed menu still says
  # the map is not showing everything.
  defp changed_count(assigns) do
    modes =
      Enum.count(
        @mode_ids,
        &(MapSet.member?(assigns.enabled, &1) != Enum.member?(@default_enabled, &1))
      )

    details =
      Enum.count(
        @details,
        &(MapSet.member?(assigns.details, &1) != Enum.member?(@default_details, &1))
      )

    places = Enum.count(@place_ids, &(not MapSet.member?(assigns.places, &1)))

    modes + details + places + MapSet.size(assigns.hidden)
  end

  defp changes_label(1), do: "1 change"
  defp changes_label(count), do: "#{count} changes"

  # Rail goes by its name in the middle of the map: National Rail in Britain,
  # regional rail elsewhere.
  defp mode_name(category, [[west, south], [east, north]]),
    do: RouteTypes.label(category, Britain.contains?((west + east) / 2, (south + north) / 2))

  defp mode_name(category, nil), do: RouteTypes.label(category)

  # Catalog ids are free text; DOM ids keep only the safe characters.
  defp dom_key(id), do: String.replace(id, ~r/[^A-Za-z0-9_-]/, "_")

  # The one place a download's state becomes a word and a state role
  # (DESIGN.md section 3.1).
  defp import_state(%{status: "queued"}), do: {"Waiting", "neutral"}
  defp import_state(%{status: "importing"}), do: {"Downloading", "progress"}
  defp import_state(%{status: "failed"}), do: {"Failed", "failure"}
  defp import_state(_feed_import), do: nil

  defp in_flight?(feed_import),
    do: match?(%{status: s} when s in ~w(queued importing), feed_import)

  attr :id, :string, required: true
  attr :on, :boolean, required: true
  attr :label, :string, required: true
  attr :rest, :global, include: ~w(disabled title)

  # A row that switches one thing on the map, drawn as a checkbox.
  defp toggle(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      role="checkbox"
      aria-checked={to_string(@on)}
      class="tm-toggle"
      {@rest}
    >
      <span class="tm-check" aria-hidden="true"></span>
      <span class="tm-toggle-label ui-truncate">{@label}</span>
    </button>
    """
  end

  attr :text, :string, required: true, doc: "the field's text these results are for"
  attr :query, :string, required: true
  attr :results, :map, required: true
  attr :nearby, :map, required: true
  attr :view?, :boolean, required: true
  attr :feeds, :list, required: true
  attr :imports, :map, required: true

  # What the box's text finds, or, while it is empty, what is near the view.
  defp search_results(assigns) do
    {count, stations} = assigns.nearby.stations
    agencies = Map.get(assigns.nearby, :agencies, [])

    groups =
      cond do
        assigns.query != "" ->
          assigns.results.groups

        not assigns.view? ->
          []

        stations != [] ->
          rows = Enum.map(stations, &in_view_row(&1, assigns.feeds))
          [%{kind: :station, label: "Stations in view", count: count, results: rows}]

        agencies != [] ->
          [%{kind: :agency, label: "Agencies for this area", results: agencies}]

        true ->
          []
      end

    assigns =
      assign(assigns,
        groups: groups,
        more: if(assigns.query == "" and assigns.view?, do: count - length(stations), else: 0)
      )

    ~H"""
    <section id="search-results" aria-label="Search" data-query={@text} class="tm-menu tm-results">
      <p :if={@query != "" and @results.close?} class="ui-hint tm-results-note">
        No exact match. Close spellings:
      </p>
      <div id="search-options" role="listbox" aria-label="Search results">
        <div
          :for={group <- @groups}
          id={"search-group-#{group.kind}"}
          role="group"
          aria-labelledby={"search-group-#{group.kind}-title"}
          class="tm-group"
        >
          <div
            id={"search-group-#{group.kind}-title"}
            class="ui-label tm-group-title"
            role="presentation"
          >
            <span>{group.label}</span>
            <span :if={group[:count]} class="ui-num">{format_count(group.count)}</span>
          </div>
          <.option
            :for={result <- group.results}
            result={result}
            standing={standing(result, @feeds, @imports)}
          />
        </div>
      </div>
      <p :if={@more > 0} class="ui-hint tm-results-note">
        Zoom in to list the other {format_count(@more)}.
      </p>
      <%= cond do %>
        <% @query != "" and @groups == [] -> %>
          <p id="search-empty" class="ui-empty">
            Nothing matches “{@query}”. Try a station, a line, a city or an agency.
          </p>
        <% @query == "" and not @view? -> %>
          <p class="ui-loading" role="status">Loading the stations in view…</p>
        <% @groups == [] -> %>
          <p id="search-empty" class="ui-empty">
            No agency is known here. Search for a city or an agency.
          </p>
        <% true -> %>
      <% end %>
    </section>
    """
  end

  attr :result, :map, required: true
  attr :standing, :any, required: true

  # One result is one row and one action.
  defp option(assigns) do
    ~H"""
    <div
      id={"result-" <> dom_key(@result.key)}
      role="option"
      aria-selected="false"
      aria-disabled={match?({:downloading, _}, @standing) && "true"}
      phx-click="pick"
      phx-value-key={@result.key}
      class="tm-option"
    >
      <span class="tm-row-text">
        <span class="tm-option-name" title={@result.name}>
          <span
            :if={@result.kind == :line}
            class="tm-swatch-line"
            style={@result.entry.color && "--swatch: #{@result.entry.color}"}
            aria-hidden="true"
          >
          </span>
          <span class="ui-truncate">{@result.name}</span>
        </span>
        <span class="tm-row-meta ui-truncate" title={@result.meta}>{@result.meta}</span>
      </span>
      <%= case @standing do %>
        <% :add -> %>
          <span class="tm-option-word tm-row-action">Add…</span>
        <% {:downloading, %{total: total, ready: ready}} -> %>
          <.pack_progress ready={ready} total={total} />
        <% {state, %{} = feed_import} when state in [:downloading, :failed] -> %>
          <.import_badge feed_import={feed_import} />
        <% {:failed, nil} -> %>
          <.import_badge feed_import={%{status: "failed"}} />
        <% _ -> %>
      <% end %>
    </div>
    """
  end

  # In the list of stations in view the city goes without saying.
  defp in_view_row(%{entry: station} = result, feeds) do
    lines = Enum.join(station.line_names, ", ")
    modes = Finder.station_modes(station, feeds)

    meta = [Enum.join(modes, " · "), lines] |> Enum.reject(&(&1 == "")) |> Enum.join(" · ")

    %{result | meta: meta}
  end

  defp results_label(0), do: "No results"
  defp results_label(1), do: "1 result"
  defp results_label(count), do: "#{format_count(count)} results"

  attr :requests, :list, required: true
  attr :feeds, :list, required: true
  attr :imports, :map, required: true

  # How the downloads this visitor asked for are going, at the top of the map.
  defp download_notices(assigns) do
    ~H"""
    <div
      :if={@requests != []}
      id="download-notice"
      phx-hook=".DownloadNotices"
      phx-mounted={JS.ignore_attributes(["style"])}
      tabindex="-1"
      class="tm-download-notices"
    >
      <.download_notice
        :for={request <- @requests}
        request={request}
        state={download_state(request, @feeds, @imports)}
      />
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".DownloadNotices">
      // The map's own failure notice takes the same place; these go under it,
      // and the map's loading status under these (`--tm-notices`).
      export default {
        mounted() {
          const notice = document.querySelector("[data-map-notice]")
          this.place = () => {
            const height = notice?.offsetHeight
            this.el.style.marginTop = height ? `calc(${height}px + var(--space-3))` : ""
            document.documentElement.style.setProperty("--tm-notices", `${this.el.offsetHeight}px + var(--space-3)`)
          }
          this.observer = new ResizeObserver(this.place)
          this.observer.observe(this.el)
          if (notice) this.observer.observe(notice)
          this.place()
        },
        updated() {
          this.place()
        },
        destroyed() {
          this.observer.disconnect()
          document.documentElement.style.removeProperty("--tm-notices")
        },
      }
    </script>
    """
  end

  attr :request, :map, required: true
  attr :state, :any, required: true

  defp download_notice(assigns) do
    ~H"""
    <div
      id={"download-#{dom_key(@request.key)}"}
      class="ui-notice"
      data-status={elem(@state, 0)}
      role={if elem(@state, 0) == :failure, do: "alert", else: "status"}
    >
      <span class="tm-notice-text">{elem(@state, 1)}</span>
      <span class="ui-button-group ui-notice-end">
        <button
          :if={elem(@state, 0) == :success}
          type="button"
          phx-click="show-download"
          phx-value-key={@request.key}
          class="ui-button ui-button--small"
        >
          Show on map
        </button>
        <button
          :if={elem(@state, 0) == :failure}
          type="button"
          phx-click="retry-download"
          phx-value-key={@request.key}
          class="ui-button ui-button--small"
        >
          Retry
        </button>
        <button
          type="button"
          phx-click="dismiss-download"
          phx-value-key={@request.key}
          class="ui-button ui-button--ghost ui-button--small"
          aria-label="Dismiss"
        >
          <.icon name="close" />
        </button>
      </span>
    </div>
    """
  end

  # The state role and the words of a download. It is over once every agency
  # asked for is on the map or has been turned away.
  defp download_state(request, feeds, imports) do
    %{ready: ready, failed: failed, total: total} = package_progress(request, feeds, imports)

    cond do
      ready + failed < total and request.kind == :package ->
        {:progress, "Downloading #{request.label}: #{ready} of #{agencies_label(total)}"}

      ready + failed < total ->
        {:progress, "Downloading #{request.label}…"}

      ready == 0 ->
        reason = failure_reason(request.catalog_ids, imports)
        {:failure, "#{request.label} could not be downloaded#{reason}"}

      failed > 0 ->
        {:success,
         "#{request.label} is on the map. " <>
           "#{failed} of #{agencies_label(total)} could not be downloaded."}

      true ->
        {:success, "#{request.label} is on the map."}
    end
  end

  # ": the first reason given", ending the sentence.
  defp failure_reason(catalog_ids, imports) do
    case Enum.find_value(catalog_ids, &failed_because(imports[&1])) do
      nil -> "."
      reason -> ": " <> String.trim_trailing(reason, ".") <> "."
    end
  end

  defp failed_because(%{status: "failed", error: error}), do: error
  defp failed_because(_feed_import), do: nil

  attr :adding, :map, required: true
  attr :feeds, :list, required: true
  attr :imports, :map, required: true

  # What would be downloaded, asked before anything is (DESIGN.md section
  # 12.5): it is added for every visitor.
  defp add_dialog(assigns) do
    %{adding: adding, feeds: feeds, imports: imports} = assigns
    progress = package_progress(adding, feeds, imports)
    wanted = length(wanted(adding.catalog_ids, feeds, imports))

    {title, action} =
      case {adding.kind, wanted} do
        {_kind, 0} -> {"Nothing left to add", nil}
        {:agency, _} -> {"Add #{adding.label}?", "Add agency"}
        {:package, _} -> {"Add #{agencies_label(wanted)}?", "Add #{agencies_label(wanted)}"}
      end

    assigns =
      assign(assigns,
        title: title,
        action: action && if(progress.failed > 0, do: "Retry download", else: action),
        failure:
          progress.failed > 0 &&
            failure_text(adding, progress, failure_reason(adding.catalog_ids, imports)),
        downloaded: MapSet.new(feeds, & &1.catalog_id)
      )

    ~H"""
    <dialog
      id="add-dialog"
      class="ui-dialog tm-add-dialog"
      phx-hook="ModalDialog"
      phx-mounted={JS.ignore_attributes(["open"])}
      data-cancel="cancel-add"
      data-next="#download-notice"
      aria-labelledby="add-dialog-title"
    >
      <div class="ui-dialog-header">
        <h2 id="add-dialog-title" class="ui-dialog-title">{@title}</h2>
      </div>
      <div class="ui-dialog-body tm-add-body">
        <div :if={@failure} id="add-failure" class="ui-notice" data-status="failure" role="alert">
          {@failure}
        </div>
        <div :if={@adding.error} id="add-error" class="ui-notice" data-status="failure" role="alert">
          {@adding.error}
        </div>
        <p>{@adding.place}</p>
        <ul
          :if={@adding.kind == :package}
          id="add-members"
          class="tm-list tm-add-list"
          tabindex="0"
          aria-label="Agencies"
        >
          <li :for={{catalog_id, label} <- @adding.members} class="tm-add-member">
            <span class="ui-truncate" title={label}>{label}</span>
            <span class="ui-hint">{member_word(catalog_id, @downloaded, @imports)}</span>
          </li>
        </ul>
        <p>Every visitor sees what is added. A large agency can take several minutes to download.</p>
      </div>
      <div class="ui-dialog-footer">
        <button id="add-cancel" type="button" class="ui-button" phx-click="cancel-add" autofocus>
          Cancel
        </button>
        <button
          :if={@action}
          id="add-confirm"
          type="button"
          class="ui-button ui-button--primary"
          phx-click="confirm-add"
          phx-disable-with="Adding…"
        >
          {@action}
        </button>
      </div>
    </dialog>
    """
  end

  defp failure_text(%{kind: :agency, label: label}, _progress, reason),
    do: "#{label} could not be downloaded#{reason}"

  defp failure_text(_adding, %{failed: failed, total: total}, reason),
    do: "#{failed} of #{agencies_label(total)} could not be downloaded#{reason}"

  defp member_word(catalog_id, downloaded, imports) do
    cond do
      MapSet.member?(downloaded, catalog_id) -> "On the map"
      in_flight?(imports[catalog_id]) -> "Downloading"
      match?(%{status: "failed"}, imports[catalog_id]) -> "Failed"
      true -> nil
    end
  end

  attr :feed_import, :map, required: true

  defp import_badge(assigns) do
    {word, role} = import_state(assigns.feed_import)
    assigns = assign(assigns, word: word, role: role)

    ~H"""
    <span class="ui-badge tm-row-action" data-status={@role}>
      <span :if={@role == "progress"} class="ui-dot"></span>{@word}
    </span>
    """
  end

  attr :id, :string, required: true
  attr :package, :map, required: true
  attr :progress, :map, required: true

  defp package_row(assigns) do
    ~H"""
    <li id={@id} class="tm-row">
      <span class="tm-row-text">
        <span class="ui-row-name ui-clamp" title={@package.label}>{@package.label}</span>
        <span class="tm-row-meta ui-truncate" title={@package.place}>
          {agencies_label(@progress.total)}<span class="ui-sep">·</span>{@package.place}
        </span>
      </span>
      <.package_action package={@package} progress={@progress} />
    </li>
    """
  end

  attr :package, :map, required: true
  attr :progress, :map, required: true

  # Like a single agency's action, with a running count while it downloads.
  # A pack is done once every member has landed or been turned away.
  defp package_action(assigns) do
    ~H"""
    <%= cond do %>
      <% @progress.pending > 0 -> %>
        <.pack_progress ready={@progress.ready} total={@progress.total} />
      <% @progress.ready > 0 and @progress.ready + @progress.failed == @progress.total -> %>
        <button
          type="button"
          phx-click="show-package"
          phx-value-id={@package.id}
          class="ui-button ui-button--quiet ui-button--small tm-row-action"
        >
          Show
        </button>
      <% true -> %>
        <button
          id={"add-package-#{@package.id}"}
          type="button"
          phx-click="ask-package"
          phx-value-id={@package.id}
          class="ui-button ui-button--small tm-row-action"
        >
          {if @progress.ready > 0, do: "+ Add rest", else: "+ Add"}
        </button>
    <% end %>
    """
  end

  attr :ready, :integer, required: true
  attr :total, :integer, required: true

  defp pack_progress(assigns) do
    ~H"""
    <div
      class="ui-progress ui-progress--labeled tm-pack-progress tm-row-action"
      data-status="progress"
      style={"--value: #{percent(@ready, @total)}%"}
      role="progressbar"
      aria-valuenow={percent(@ready, @total)}
      aria-valuemin="0"
      aria-valuemax="100"
      aria-label={"Downloading: #{@ready} of #{@total} agencies"}
    >
      <div class="ui-progress-fill"></div>
      <span class="ui-progress-label">{@ready}/{@total}</span>
      <span class="ui-progress-label ui-progress-label--on-fill" aria-hidden="true">
        {@ready}/{@total}
      </span>
    </div>
    """
  end

  defp percent(_part, 0), do: 0
  defp percent(part, total), do: round(part * 100 / total)

  defp route_count(counts, cat), do: Map.get(counts, cat, 0)

  # Thousands are grouped from 10,000 up (DESIGN.md section 11).
  defp format_count(count) when count >= 10_000 do
    count
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  defp format_count(count), do: Integer.to_string(count)
end
