defmodule TransitmapsWeb.MapLiveTest do
  use TransitmapsWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  test "renders the map with a single closed filter menu", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#transit-explorer")
    assert has_element?(view, "#transit-map[phx-hook='TransitMap']")
    assert has_element?(view, "#map-menu-button[aria-expanded='false']")
    refute has_element?(view, "#map-menu")
    assert has_element?(view, "#map-control-stack")
    assert has_element?(view, ".map-loading [role='progressbar']")
  end

  test "opens and closes the filter menu", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#map-menu-button") |> render_click()
    assert has_element?(view, "#map-menu-button[aria-expanded='true']")
    assert has_element?(view, "#map-menu #agency-menu")
    assert has_element?(view, "#map-menu #layer-toggle-metro")
    assert has_element?(view, "#map-menu #details-menu")
    assert has_element?(view, "#map-menu #places-menu")

    view |> element("#map-menu-button") |> render_click()
    refute has_element?(view, "#map-menu")

    view |> element("#map-menu-button") |> render_click()
    render_keydown(view, "close-menu", %{"key" => "Escape"})
    refute has_element?(view, "#map-menu")
  end

  @london [[-0.6, 51.3], [0.4, 51.7]]

  defp report_view(view, feeds, bounds) do
    view
    |> element("#transit-map")
    |> render_hook("view", %{"feeds" => feeds, "bounds" => bounds})
  end

  defp search(view, query) do
    view |> form("#search-form", search: %{query: query}) |> render_change()
  end

  defp focus_search(view), do: view |> element("#search-input") |> render_focus()

  # As the box's hook does, with what the field says.
  defp close_search(view, text),
    do: render_hook(view, "close-search", %{"search" => %{"query" => text}})

  defp pick(view, key), do: view |> element("#result-#{key}") |> render_click()

  defp station_key(view) do
    [key] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#search-options [id^='result-station-']")
      |> LazyHTML.attribute("phx-value-key")
      |> Enum.take(1)

    key
  end

  test "the search box is always there and the menu has no search of its own", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#search-form[role='search'] #search-input[role='combobox']")
    assert has_element?(view, "#search-input[aria-expanded='false']")
    refute has_element?(view, "#search-results")
    refute has_element?(view, "#search-status", ~r/\S/)

    view |> element("#map-menu-button") |> render_click()
    refute has_element?(view, "#map-menu input")
    refute has_element?(view, "#search-menu")
    assert has_element?(view, "#map-menu #agency-menu #packages-toggle")
  end

  test "the results and the filters are never open together", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#map-menu-button") |> render_click()
    focus_search(view)
    assert has_element?(view, "#search-results #search-options[role='listbox']")
    assert has_element?(view, "#search-input[aria-expanded='true']")
    refute has_element?(view, "#map-menu")

    view |> element("#map-menu-button") |> render_click()
    assert has_element?(view, "#map-menu")
    refute has_element?(view, "#search-results")

    focus_search(view)
    close_search(view, "")
    refute has_element?(view, "#search-results")
  end

  test "text still on its way when the results close doesn't open them again", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    # Escape comes before "nairobi" is searched for.
    search(view, "nai")
    close_search(view, "nairobi")
    search(view, "nairobi")
    refute has_element?(view, "#search-results")

    # So does a click on a result, and the text after it is only kept.
    focus_search(view)
    view |> element("#search-group-city [role='option']", "Nairobi") |> render_click()
    search(view, "nairobi k")
    refute has_element?(view, "#search-results")
    assert has_element?(view, "#search-input[value='nairobi k']")

    # Once the box is used again, typing opens it.
    focus_search(view)
    close_search(view, "nairobi k")
    search(view, "nairobi")
    assert has_element?(view, "#search-results")
  end

  test "keeps the text over a lost connection, with the results closed", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#search-form[phx-auto-recover='recover-search']")

    render_hook(view, "recover-search", %{"search" => %{"query" => "euston"}})
    assert has_element?(view, "#search-input[value='euston']")
    refute has_element?(view, "#search-results")
  end

  test "spaces alone are an empty box, and very long text is cut", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    search(view, "   ")
    assert has_element?(view, "#search-results", "Loading the stations in view")
    refute has_element?(view, "#search-clear")

    render_hook(view, "search", %{"search" => %{"query" => String.duplicate("a ", 5_000)}})

    [value] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#search-input")
      |> LazyHTML.attribute("value")

    assert String.length(value) == 100
  end

  test "clearing the box lists what is nearby again", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    search(view, "zzzzqq")
    assert has_element?(view, "#search-empty", "Nothing matches “zzzzqq”")
    assert has_element?(view, "#search-status", "No results")

    view |> element("#search-clear") |> render_click()
    refute has_element?(view, "#search-clear")
    assert has_element?(view, "#search-results", "Loading the stations in view")
  end

  test "picking a city flies to it, and submitting takes the first result", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#search-form", search: %{query: "nairobi"}) |> render_submit()

    assert_push_event(view, "fly-to", %{bounds: [[_, _], [_, _]]})
    assert_push_event(view, "search-picked", %{})
    refute has_element?(view, "#search-results")

    focus_search(view)
    assert has_element?(view, "#search-group-city [role='option']", "Nairobi")
  end

  describe "searching downloaded agencies" do
    @describetag :capture_log

    import Ecto.Query, only: [from: 2]

    alias Transitmaps.{GtfsFixture, Repo}
    alias Transitmaps.Gtfs.{Feed, Importer, Stop}

    setup do
      GtfsFixture.write!("tmp/fixtures/tiny-gtfs.zip")
      on_exit(fn -> File.rm("tmp/fixtures/tiny-gtfs.zip") end)
      {:ok, feed} = Importer.import_feed("gb-rail", "tmp/fixtures/tiny-gtfs.zip")
      %{feed: feed}
    end

    test "picking a station opens it on the map", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      search(view, "station 2")
      assert has_element?(view, "#search-group-station [role='option']", "Station 2")
      assert has_element?(view, "#search-status", "result")

      pick(view, station_key(view))
      assert_push_event(view, "show-station", %{name: "Station 2", lng: lng, lat: lat})
      assert is_float(lng) and is_float(lat)
      refute has_element?(view, "#search-results")
    end

    test "picking what is switched off switches it on", %{conn: conn, feed: feed} do
      {:ok, view, _html} = live(conn, ~p"/?modes=bus&hide=#{feed.id}")

      search(view, "station 2")
      pick(view, station_key(view))

      assert_push_event(view, "categories-changed", %{enabled: enabled})
      assert Enum.sort(enabled) == ["bus", "rail"]
      assert_push_event(view, "agencies-hidden", %{hidden: []})
      assert_push_event(view, "show-station", %{})
      assert has_element?(view, ~s{#transit-map[data-hidden='[]']})
    end

    test "picking a station leaves a hidden agency hidden when another is there", %{
      conn: conn,
      feed: feed
    } do
      trams = Repo.insert!(%Feed{name: "search-trams", label: "Trams"})

      [station] = Repo.all(from s in Stop, where: s.feed_id == ^feed.id and s.name == "Station 2")

      Repo.insert!(%Stop{
        feed_id: trams.id,
        stop_id: "t2",
        name: "Station 2",
        lon: station.lon,
        lat: station.lat,
        categories: ["tram"],
        lines: []
      })

      # Trams are on, but nobody on show runs any there.
      {:ok, view, _html} = live(conn, ~p"/?modes=tram&hide=#{trams.id}")
      search(view, "station 2")
      pick(view, station_key(view))

      assert_push_event(view, "categories-changed", %{enabled: enabled})
      assert Enum.sort(enabled) == ["rail", "tram"]
      refute_push_event(view, "agencies-hidden", %{})
    end

    test "an open search finds the stations listed since", %{conn: conn, feed: feed} do
      {:ok, view, _html} = live(conn, ~p"/")

      search(view, "zzyzx")
      assert has_element?(view, "#search-empty")

      Repo.insert!(%Stop{
        feed_id: feed.id,
        stop_id: "late",
        name: "Zzyzx",
        lon: -0.2,
        lat: 51.6,
        categories: ["rail"],
        lines: []
      })

      send(view.pid, :search_lists_changed)
      assert has_element?(view, "#search-group-station [role='option']", "Zzyzx")
    end

    test "picking a line frames it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      search(view, "t1")
      view |> element("#search-group-line [role='option']") |> render_click()

      assert_push_event(view, "show-line", %{
        name: "T1",
        category: "rail",
        bounds: [[_, _], [_, _]]
      })
    end

    test "picking an agency on the map flies to it", %{conn: conn, feed: feed} do
      {:ok, view, _html} = live(conn, ~p"/")

      search(view, "national rail")
      refute has_element?(view, "#result-agency-on-map-#{feed.id}", "Add")
      pick(view, "agency-on-map-#{feed.id}")

      assert_push_event(view, "fly-to", %{bounds: [[_, _], [_, _]]})
      refute has_element?(view, "#add-dialog")
    end

    test "an empty box lists the stations in view", %{conn: conn, feed: feed} do
      {:ok, view, _html} = live(conn, ~p"/")

      focus_search(view)
      assert has_element?(view, "#search-results", "Loading the stations in view…")

      report_view(view, [feed.id], @london)
      assert has_element?(view, "#search-group-station-title", "Stations in view")
      assert has_element?(view, "#search-group-station-title .ui-num", "3")
      assert has_element?(view, "#search-group-station [role='option']", "National Rail · T1")
      refute has_element?(view, "#search-group-station [role='option']", "London")

      pick(view, station_key(view))
      assert_push_event(view, "show-station", %{})
    end
  end

  describe "an address that names what is open" do
    @describetag :capture_log

    alias Transitmaps.GtfsFixture
    alias Transitmaps.Gtfs.Importer

    setup do
      GtfsFixture.write!("tmp/fixtures/tiny-gtfs.zip")
      on_exit(fn -> File.rm("tmp/fixtures/tiny-gtfs.zip") end)
      {:ok, feed} = Importer.import_feed("gb-rail", "tmp/fixtures/tiny-gtfs.zip")
      %{feed: feed}
    end

    # The title as the first render of the page writes it.
    defp title(conn, params) do
      conn
      |> get(~p"/?#{params}")
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.query("title")
      |> LazyHTML.text()
      |> String.split()
      |> Enum.join(" ")
    end

    test "titles the page with a real station", %{conn: conn} do
      assert title(conn, station: "51.52000,-0.10000,station 2") == "Station 2 · Transit Maps"
    end

    test "never prints a name the search doesn't know", %{conn: conn} do
      default = "Transit Maps · Explore public transport"

      for params <- [
            [station: "51.52000,-0.10000,Made up"],
            # A real name, a long way from where it is.
            [station: "48.85000,2.35000,Station 2"],
            [station: "nonsense"],
            # Numbers no place has.
            [station: "51.52000,1.0e200,Station 2"],
            [line: "rail~Nobody~Made up~#000000"]
          ] do
        assert title(conn, params) == default
      end
    end

    test "titles the page with a real line", %{conn: conn} do
      assert title(conn, line: "rail~Tiny Rail~T1~#000000") == "T1 · Transit Maps"
    end

    test "tells the map where a line it can't see is", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      view
      |> element("#transit-map")
      |> render_hook("line-bounds", %{"category" => "rail", "name" => "T1"})

      assert_reply(view, %{bounds: [[_, _], [_, _]]})
    end

    test "a line that isn't drawn is nowhere to go to", %{conn: conn, feed: feed} do
      for filters <- ["modes=metro", "hide=#{feed.id}"] do
        {:ok, view, _html} = live(conn, "/?#{filters}")

        view
        |> element("#transit-map")
        |> render_hook("line-bounds", %{"category" => "rail", "name" => "T1"})

        assert_reply(view, %{bounds: nil})
      end
    end
  end

  describe "adding agencies" do
    @describetag :capture_log

    alias Transitmaps.Agencies
    alias Transitmaps.GtfsFixture

    setup do
      GtfsFixture.write!("tmp/fixtures/tiny-gtfs.zip")
      on_exit(fn -> File.rm("tmp/fixtures/tiny-gtfs.zip") end)
    end

    test "asks before downloading, and says when it is on the map", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      search(view, "tiny")
      assert has_element?(view, "#result-agency-mdb-9001", "Add…")

      pick(view, "agency-mdb-9001")
      assert has_element?(view, "#add-dialog #add-dialog-title", "Add Tiny Rail?")
      assert has_element?(view, "#add-dialog", "Every visitor sees what is added.")
      refute has_element?(view, "#search-results")
      refute Agencies.get_import("mdb-9001")

      view |> element("#add-cancel") |> render_click()
      refute has_element?(view, "#add-dialog")
      refute Agencies.get_import("mdb-9001")

      # Closing the dialog gives the field its focus back.
      focus_search(view)
      pick(view, "agency-mdb-9001")
      view |> element("#add-confirm", "Add agency") |> render_click()
      refute has_element?(view, "#add-dialog")
      assert %{status: "queued"} = Agencies.get_import("mdb-9001")

      notice = "#download-notice #download-agency-mdb-9001"
      assert has_element?(view, notice <> "[data-status='progress']", "Downloading Tiny Rail…")

      focus_search(view)
      assert has_element?(view, "#result-agency-mdb-9001[aria-disabled='true']", "Waiting")
      pick(view, "agency-mdb-9001")
      assert has_element?(view, "#search-results")

      # The worker is off in tests; run the queued download the way it would.
      Agencies.run_import("mdb-9001")

      # Waits for the view to have handled the news.
      render(view)
      assert_push_event(view, "feeds-changed", %{feeds: [%{id: _}]})
      assert has_element?(view, notice <> "[data-status='success']", "Tiny Rail is on the map.")
      # The map stays where it was until asked.
      refute_push_event(view, "fly-to", %{})

      view |> element(notice <> " button", "Show on map") |> render_click()
      assert_push_event(view, "fly-to", %{bounds: _})

      view |> element(notice <> " button[aria-label='Dismiss']") |> render_click()
      refute has_element?(view, "#download-notice")
    end

    test "adds nothing twice when another visitor was first", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      search(view, "tiny")
      pick(view, "agency-mdb-9001")

      {:ok, _import} = Agencies.request("mdb-9001")
      Agencies.run_import("mdb-9001")

      # The click was on its way when the dialog lost its button.
      assert has_element?(view, "#add-dialog-title", "Nothing left to add")
      refute has_element?(view, "#add-confirm")
      render_hook(view, "confirm-add", %{})

      assert has_element?(view, "#add-error", "Another visitor has just added it.")
      refute has_element?(view, "#download-notice")
      assert %{status: "ready"} = Agencies.get_import("mdb-9001")
    end

    test "says why a download failed, and offers to try again", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      search(view, "broken")
      pick(view, "agency-mdb-9002")
      view |> element("#add-confirm") |> render_click()
      Agencies.run_import("mdb-9002")

      notice = "#download-agency-mdb-9002[role='alert']"
      assert has_element?(view, notice, "Broken Buses could not be downloaded: ")

      view |> element(notice <> " button", "Retry") |> render_click()
      assert has_element?(view, "#add-failure", "could not be downloaded")
      assert has_element?(view, "#add-confirm", "Retry download")
    end

    test "adds a pack from the menu, counting its agencies", %{conn: conn} do
      GtfsFixture.write!("tmp/fixtures/bart.zip", stops: [{-122.27, 37.80}, {-122.40, 37.79}])
      on_exit(fn -> File.rm("tmp/fixtures/bart.zip") end)

      {:ok, view, _html} = live(conn, ~p"/")
      view |> element("#map-menu-button") |> render_click()
      view |> element("#packages-toggle") |> render_click()
      assert has_element?(view, "#packages-North_America #package-bay-area", "2 agencies")

      view |> element("#add-package-bay-area") |> render_click()
      assert has_element?(view, "#add-dialog-title", "Add 2 agencies?")
      assert has_element?(view, "#add-members li", "Bay Area Rapid Transit")
      refute Agencies.get_import("mdb-53")

      view |> element("#add-confirm", "Add 2 agencies") |> render_click()
      refute_push_event(view, "fly-to", %{})

      assert has_element?(
               view,
               "#download-package-bay-area",
               "Downloading San Francisco Bay Area: 0 of 2 agencies"
             )

      assert has_element?(view, "#package-bay-area [role='progressbar']", "0/2")

      # One member's download lands, the other's file is missing.
      Agencies.run_import("mdb-53")
      assert has_element?(view, "#download-package-bay-area", "1 of 2 agencies")
      Agencies.run_import("mdb-2455")

      assert has_element?(
               view,
               "#download-package-bay-area[data-status='success']",
               "San Francisco Bay Area is on the map. 1 of 2 agencies could not be downloaded."
             )
    end

    test "a pack's dialog says which members are already on the map", %{conn: conn} do
      GtfsFixture.write!("tmp/fixtures/bart.zip", stops: [{-122.27, 37.80}, {-122.40, 37.79}])
      on_exit(fn -> File.rm("tmp/fixtures/bart.zip") end)
      {:ok, _import} = Agencies.request("mdb-53")
      Agencies.run_import("mdb-53")

      {:ok, view, _html} = live(conn, ~p"/")
      view |> element("#map-menu-button") |> render_click()
      view |> element("#packages-toggle") |> render_click()
      view |> element("#add-package-bay-area", "Add rest") |> render_click()

      assert has_element?(view, "#add-dialog-title", "Add 1 agency?")
      assert has_element?(view, "#add-members li", "On the map")

      view |> element("#add-confirm", "Add 1 agency") |> render_click()
      assert %{status: "queued"} = Agencies.get_import("mdb-2455")
      assert %{status: "ready"} = Agencies.get_import("mdb-53")
    end

    test "lists the agencies in view, each of which can be hidden", %{conn: conn} do
      {:ok, feed} = Transitmaps.Gtfs.Importer.import_feed("gb-rail", "tmp/fixtures/tiny-gtfs.zip")
      {:ok, view, _html} = live(conn, ~p"/")

      view |> element("#transit-map") |> render_hook("view", %{"feeds" => [feed.id]})
      view |> element("#map-menu-button") |> render_click()

      toggle = "#agencies-in-view #agency-toggle-#{feed.id}"
      assert has_element?(view, toggle <> "[aria-checked='true']", "National Rail")
      assert has_element?(view, "#layer-toggle-rail:not([disabled])")

      view |> element(toggle) |> render_click()
      assert has_element?(view, toggle <> "[aria-checked='false']")
      assert_push_event(view, "agencies-hidden", %{hidden: [_]})

      # Nothing in view: the list says so and the modes have nothing to count.
      view |> element("#transit-map") |> render_hook("view", %{"feeds" => []})
      refute has_element?(view, toggle)
      assert has_element?(view, "#layer-toggle-rail[disabled]")
    end
  end

  test "offers to search where nothing is downloaded, once the map has said so", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#empty-view")
    refute has_element?(view, "#view-summary")

    view |> element("#transit-map") |> render_hook("view", %{"feeds" => []})
    assert has_element?(view, "#view-summary", "0 agencies")

    search(view, "victoria")
    close_search(view, "victoria")

    view |> element("#empty-view-search") |> render_click()
    assert has_element?(view, "#search-results")
    assert has_element?(view, "#search-input[value='']")
    assert_push_event(view, "focus-search", %{})
    refute has_element?(view, "#empty-view")
  end

  test "toggles map details", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#map-menu-button") |> render_click()
    assert has_element?(view, "#map-detail-labels[aria-checked='true']")

    view |> element("#map-detail-labels") |> render_click()
    assert has_element?(view, "#map-detail-labels[aria-checked='false']")
  end

  test "line names have their own map detail, separate from station names", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, ~s{#transit-map[data-details='["labels","lines","stops"]']})

    view |> element("#map-menu-button") |> render_click()
    assert has_element?(view, "#map-detail-lines[aria-checked='true']")

    view |> element("#map-detail-lines") |> render_click()
    assert has_element?(view, "#map-detail-lines[aria-checked='false']")
    assert has_element?(view, "#map-detail-labels[aria-checked='true']")
  end

  test "toggles a place category and pushes it to the map", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#map-menu-button") |> render_click()
    assert has_element?(view, "#place-toggle-shopping[aria-checked='true']")

    view |> element("#place-toggle-shopping") |> render_click()
    assert has_element?(view, "#place-toggle-shopping[aria-checked='false']")

    view |> element("#place-toggle-shopping") |> render_click()
    assert has_element?(view, "#place-toggle-shopping[aria-checked='true']")
  end

  test "shows and hides every place category at once", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#map-menu-button") |> render_click()

    view |> element("#group-toggle-places") |> render_click()
    assert has_element?(view, "#place-toggle-food[aria-checked='false']")
    assert has_element?(view, "#place-toggle-essentials[aria-checked='false']")

    view |> element("#group-toggle-places") |> render_click()
    assert has_element?(view, "#place-toggle-food[aria-checked='true']")
    assert has_element?(view, "#place-toggle-essentials[aria-checked='true']")
  end

  test "keeps what the map shows in the URL", %{conn: conn} do
    # The visual fixture has routes of every mode, so none is switched off.
    {:ok, view, _html} = live(conn, ~p"/?visual_test=1")
    view |> element("#transit-map") |> render_hook("view", %{"feeds" => [1]})

    view |> element("#map-menu-button") |> render_click()
    view |> element("#layer-toggle-bus") |> render_click()
    assert_push_event(view, "url-state", %{query: "modes=bus,ferry,intercity,metro,rail,tram"})

    view |> element("#map-detail-labels") |> render_click()

    assert_push_event(view, "url-state", %{
      query: "modes=bus,ferry,intercity,metro,rail,tram&details=lines,stops"
    })
  end

  test "opens with the filters the URL names", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/?modes=bus,nonsense&details=&places=food&hide=7,x")

    assert has_element?(view, ~s{#transit-map[data-enabled='["bus"]']})
    assert has_element?(view, ~s{#transit-map[data-details='[]']})
    assert has_element?(view, ~s{#transit-map[data-places='["food"]']})
    assert has_element?(view, ~s{#transit-map[data-hidden='[7]']})
  end

  test "restores the filters of an address gone back to", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    render_hook(view, "restore-filters", %{"query" => "?modes=bus&details=&hide=7&station=x"})

    assert_push_event(view, "categories-changed", %{enabled: ["bus"]})
    assert_push_event(view, "details-changed", %{enabled: []})
    assert_push_event(view, "agencies-hidden", %{hidden: [7]})
    refute_push_event(view, "places-changed", %{})
    refute_push_event(view, "url-state", %{})

    # The same again changes nothing.
    render_hook(view, "restore-filters", %{"query" => "?modes=bus&details=&hide=7"})
    refute_push_event(view, "categories-changed", %{})
  end

  test "Back and Forward leave the page as it is", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#map-menu-button") |> render_click()

    render_patch(view, ~p"/?station=1,2,Anywhere")
    assert has_element?(view, "#map-menu")
  end

  test "starts with every place category shown", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             ~s{#transit-map[data-places='["culture","essentials","food","outdoors","shopping"]']}
           )
  end
end
