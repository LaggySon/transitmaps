defmodule Transitmaps.CatalogTest do
  # Reads the fixture catalog loaded at application start
  # (see `config/test.exs`).
  use ExUnit.Case, async: true

  alias Transitmaps.{Catalog, Search}

  defp found(query) do
    query |> Search.words() |> Catalog.matches() |> Enum.sort() |> Enum.map(&elem(&1, 1).id)
  end

  test "keeps only live feeds that download without a key, each download once" do
    ids = Enum.map(Catalog.feeds(), & &1.id)

    assert "mdb-9001" in ids
    refute "mdb-9003" in ids, "inactive feeds are skipped"
    refute "mdb-9004" in ids, "feeds behind an API key are skipped"
    refute "mdb-9005" in ids, "a second listing of the same download is skipped"
    refute "mdb-9006" in ids, "feeds listed as having no shapes are skipped"
    assert "mdb-9007" in ids, "feeds with no features listed are offered"
    assert "mdb-2455" in ids, "a regional pack vouches for its members behind an API key"
  end

  test "labels agencies with their provider, feed name and place" do
    assert %{label: "Town Bus · Loop", place: "Kochi Prefecture, Japan"} =
             Catalog.get("jbda-town/bus")

    assert %{place: "Boston, Massachusetts, United States"} = Catalog.get("mdb-437")
  end

  test "finds an agency's live trip updates that need no key" do
    assert Catalog.realtime("mdb-9001") == ["https://example.com/rt/tiny-trip-updates.pb"]
    assert Catalog.realtime("mdb-437") == []
    refute "mdb-9101" in Enum.map(Catalog.feeds(), & &1.id), "live feeds aren't agencies to add"
  end

  test "knows where an agency is when the catalog says" do
    assert %{bounds: nil} = Catalog.get("mdb-437")
    assert Catalog.covering([[-72.0, 42.0], [-70.0, 43.0]]) == []

    # In Iceland: the middle is only in the coaches' area, the edge in the
    # trams' as well.
    view = [[-21.8, 64.1], [-18.0, 65.5]]
    assert [%{id: "mdb-9201", bounds: [[-25.0, 63.0], [-13.0, 67.0]]}] = Catalog.covering(view)
    assert [%{id: "mdb-9202"}] = Catalog.covering(view, MapSet.new(["mdb-9201"]))
    assert Catalog.covering(view, MapSet.new(["mdb-9201", "mdb-9202"])) == []
  end

  test "searches by any words of the name or place, name matches first" do
    assert found("mbta") == ["mdb-437"]
    assert found("boston transportation") == ["mdb-437"]
    assert found("tiny") == ["mdb-9001"]
    assert found("england") == ["mdb-9001"]
    assert found("   ") == []
    assert found("atlantis") == []
  end
end
