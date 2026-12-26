defmodule Transitmaps.CitiesTest do
  use ExUnit.Case, async: true

  alias Transitmaps.{Cities, Search}

  defp found(query) do
    words = Search.words(query)
    Enum.filter(Cities.all(), &Search.score(words, &1.index))
  end

  test "lists the larger of two places of one name first" do
    assert [%{name: "Paris", place: "France"} | rest] = found("paris")
    assert Enum.any?(rest, &(&1.place == "Texas, United States"))
  end

  test "knows cities by other names" do
    assert [%{name: "Munich"} | _] = found("münchen")
    assert [%{name: "Munich"} | _] = found("munchen")
    assert [%{name: "New York City"} | _] = found("nyc")
  end

  test "says which city a point is in" do
    assert %{name: "London"} = Cities.at(51.5308, -0.1238)
    assert %{name: "Croydon"} = Cities.at(51.3754, -0.0928)
    assert %{name: "New York City"} = Cities.at(40.755, -73.987)
    # Crianlarich is near no city.
    assert Cities.at(56.3904, -4.6189) == nil
  end

  test "labels a city and frames it" do
    city = Cities.at(40.755, -73.987)
    assert Cities.label(city) == "New York City, New York"
    assert 1.3 |> Cities.at(103.85) |> Cities.label() == "Singapore"
    assert 25.03 |> Cities.at(67.0) |> Cities.label() == "Karachi, Pakistan"

    [[west, south], [east, north]] = Cities.bounds(city)
    assert west < city.lon and city.lon < east
    assert south < city.lat and city.lat < north
  end
end
