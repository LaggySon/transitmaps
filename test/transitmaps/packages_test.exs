defmodule Transitmaps.PackagesTest do
  use Transitmaps.DataCase, async: true

  alias Transitmaps.{Finder, Packages}

  defp found(query) do
    %{groups: groups} = Finder.search(query, %{view: nil, feeds: [], packages: Packages.all()})
    for %{kind: :package, results: results} <- groups, result <- results, do: result.entry
  end

  test "every pack has a unique id and members listed once" do
    ids = Enum.map(Packages.all(), & &1.id)
    assert ids == Enum.uniq(ids)
    assert length(ids) >= 10

    for package <- Packages.all() do
      assert package.catalog_ids == Enum.uniq(package.catalog_ids), package.id
      assert [[west, south], [east, north]] = package.bounds
      assert west < east and south < north, package.id
    end
  end

  test "lists each region's packs together" do
    regions = Packages.all() |> Enum.map(& &1.region) |> Enum.dedup()
    assert regions == Enum.uniq(regions)
  end

  test "finds packs by name, place or the cities they cover" do
    assert [%{id: "bay-area"}] = found("bay area")
    assert [%{id: "bay-area"}] = found("Oakland")
    assert [%{id: "northeast-corridor"}] = found("philadelphia")
    assert [%{id: "france"}] = found("paris")
    assert [%{id: "canada-corridor"}] = found("montréal")
    assert [%{id: "iberia"}] = found("lisbon")
    assert [%{id: "benelux"}] = found("amsterdam")
    assert [%{id: "nordics"}] = found("oslo")
    assert found("  ") == []
  end
end
