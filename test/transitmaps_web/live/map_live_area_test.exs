defmodule TransitmapsWeb.MapLiveAreaTest do
  # Not async: the catalog is shared by every test, and this one changes it.
  use TransitmapsWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  # The fixture catalog says nothing about where its agencies are, so one is
  # given a box for as long as the test runs.
  setup do
    feeds = Transitmaps.Catalog.feeds()
    on_exit(fn -> :persistent_term.put(Transitmaps.Catalog, feeds) end)

    boxed =
      Enum.map(feeds, fn
        %{id: "mdb-437"} = feed -> %{feed | bounds: [[-71.9, 41.9], [-70.6, 42.8]]}
        feed -> feed
      end)

    :persistent_term.put(Transitmaps.Catalog, boxed)
  end

  test "an empty box lists the catalog's agencies where there are no stations", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    report_view(view, [[-71.3, 42.2], [-70.9, 42.5]])
    view |> element("#search-input") |> render_focus()
    assert has_element?(view, "#search-group-agency-title", "Agencies for this area")
    assert has_element?(view, "#result-agency-mdb-437", "Add…")

    view |> element("#result-agency-mdb-437") |> render_click()
    assert has_element?(view, "#add-dialog-title", "Massachusetts Bay")

    report_view(view, [[36.6, -1.5], [37.1, -1.1]])
    view |> element("#search-input") |> render_focus()
    assert has_element?(view, "#search-empty", "No agency is known here.")
  end

  defp report_view(view, bounds) do
    view |> element("#transit-map") |> render_hook("view", %{"feeds" => [], "bounds" => bounds})
  end
end
