defmodule Transitmaps.Cities do
  @moduledoc """
  The world's cities and towns of 15,000 people or more, so search can take a
  visitor to one and say which city a station is in.

  The list comes from GeoNames (CC BY 4.0), trimmed by `mix cities.build` into
  `priv/cities.tsv.gz`: largest first, with districts of cities left out. It
  is read on first use and kept in `:persistent_term`; two processes reading
  it at once do no harm.
  """

  alias Transitmaps.Catalog.Countries
  alias Transitmaps.{Geometry, Search}

  @cells {__MODULE__, :cells}

  # A city reaches this many km per square root of a person: how far a point
  # can be and still belong to it, and how much the map shows of it.
  @reach_km 0.0085
  @reach_factor 1.6
  @shown_km 0.0051
  @least_shown_km 2.5

  @doc """
  Every city, largest first:
  `%{key, name, region, country, place, lat, lon, population, index}`.
  """
  def all, do: elem(loaded(), 0)

  @doc """
  The city a point belongs to, or nil. The nearest for its size wins, so a
  station in a suburb that is a town of its own is that town's.
  """
  def at(lat, lon) do
    cells = elem(loaded(), 1)
    {kx, ky} = Geometry.km_scale([lon, lat])
    row = floor(lat)
    column = floor(lon)

    candidates =
      for row <- (row - 1)..(row + 1),
          column <- (column - 2)..(column + 2),
          city <- Map.get(cells, {row, column}, []) do
        km = :math.sqrt(((city.lon - lon) * kx) ** 2 + ((city.lat - lat) * ky) ** 2)
        {km / (@reach_km * :math.sqrt(city.population)), city}
      end

    case Enum.min_by(candidates, &elem(&1, 0), fn -> nil end) do
      {distance, city} when distance <= @reach_factor -> city
      _ -> nil
    end
  end

  @doc "\"London, United Kingdom\", \"New York City, New York\", \"Singapore\"."
  def label(city) do
    case city.region || city.country do
      same when same == city.name -> city.name
      place -> "#{city.name}, #{place}"
    end
  end

  @doc "The area the map shows for a city, as `[[west, south], [east, north]]`."
  def bounds(city) do
    km = max(@shown_km * :math.sqrt(city.population), @least_shown_km)
    {kx, ky} = Geometry.km_scale([city.lon, city.lat])

    [[city.lon - km / kx, city.lat - km / ky], [city.lon + km / kx, city.lat + km / ky]]
  end

  defp loaded do
    case :persistent_term.get(@cells, nil) do
      nil ->
        loaded = load()
        :persistent_term.put(@cells, loaded)
        loaded

      loaded ->
        loaded
    end
  end

  # The list, and the same cities by the one-degree cell each is in.
  defp load do
    cities =
      :transitmaps
      |> Application.app_dir("priv/cities.tsv.gz")
      |> File.read!()
      |> :zlib.gunzip()
      |> String.split("\n", trim: true)
      |> Enum.with_index(1)
      |> Enum.map(&city/1)

    {cities, Enum.group_by(cities, &{floor(&1.lat), floor(&1.lon)})}
  end

  defp city({line, number}) do
    [name, others, lat, lon, population, code, state] = String.split(line, "\t")
    country = Countries.name(code)
    region = if state != "", do: state

    %{
      key: "city-#{number}",
      name: name,
      region: region,
      country: country,
      place: Enum.join(Enum.reject([region, country], &is_nil/1), ", "),
      lat: String.to_float(lat),
      lon: String.to_float(lon),
      population: String.to_integer(population),
      index: Search.index([name | String.split(others, "|", trim: true)], [region, country])
    }
  end
end
