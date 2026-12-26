defmodule Mix.Tasks.Cities.Build do
  @shortdoc "Writes priv/cities.tsv.gz from GeoNames' city list"

  @moduledoc """
  Refreshes the city list search uses (`Transitmaps.Cities`):

      mix cities.build cities15000.txt admin1CodesASCII.txt [output]

  Both files are from https://download.geonames.org/export/dump/ (the first
  inside `cities15000.zip`). The output, `priv/cities.tsv.gz` unless given,
  has one place per line, largest first, tab-separated: name, other names
  joined by "|", latitude, longitude, population, country code, and the state
  or province in the US, Canada and Australia.
  """

  use Mix.Task

  # Districts of cities, and places abandoned, historical or destroyed.
  @skipped ~w(PPLX PPLH PPLQ PPLW PPLCH)

  # What people type that GeoNames' Latin names don't offer.
  @nicknames %{
    "New York City" => ["NYC"],
    "Los Angeles" => ["LA"],
    "San Francisco" => ["SF"],
    "Washington" => ["DC"]
  }

  # Smaller places keep only their own name: their others are mostly noise.
  @other_names_from 50_000

  @states ~w(US CA AU)

  @letters %{"ø" => "o", "ł" => "l", "ß" => "ss", "æ" => "ae", "đ" => "d"}

  @impl true
  def run([cities, admin]), do: run([cities, admin, "priv/cities.tsv.gz"])

  def run([cities, admin, output]) do
    states =
      Map.new(lines(admin), fn line ->
        [code, name | _] = String.split(line, "\t")
        {code, name}
      end)

    rows =
      cities
      |> lines()
      |> Enum.flat_map(&row(String.split(&1, "\t"), states))
      |> Enum.sort_by(&elem(&1, 0), :desc)

    text = Enum.map(rows, fn {_population, row} -> [Enum.join(row, "\t"), "\n"] end)
    File.write!(output, :zlib.gzip(text))
    Mix.shell().info("#{length(rows)} cities written to #{output}")
  end

  def run(_args) do
    Mix.raise("Usage: mix cities.build cities15000.txt admin1CodesASCII.txt [output]")
  end

  defp lines(path), do: path |> File.read!() |> String.split("\n", trim: true)

  defp row(columns, states) do
    [_id, name, _ascii, others, lat, lon, _class, code, country, _cc2, admin1 | rest] = columns
    [_admin2, _admin3, _admin4, population | _] = rest
    count = String.to_integer(population)

    if code in @skipped or count <= 0 do
      []
    else
      state = if country in @states, do: Map.get(states, "#{country}.#{admin1}", ""), else: ""

      row = [
        name,
        Enum.join(other_names(name, others, count), "|"),
        degrees(lat),
        degrees(lon),
        population,
        country,
        state
      ]

      [{count, row}]
    end
  end

  # Three decimals (about 100 m), rounded on the number's exact binary value.
  defp degrees(text) do
    {value, ""} = Float.parse(text)
    {numerator, denominator} = Float.ratio(value)
    thousandths = div(abs(numerator) * 2000 + denominator, 2 * denominator)
    sign = if value < 0, do: "-", else: ""
    fraction = thousandths |> rem(1000) |> Integer.to_string() |> String.pad_leading(3, "0")

    "#{sign}#{div(thousandths, 1000)}.#{fraction}"
  end

  # The other names a visitor might type: in Latin letters, not codes, and not
  # "City of" forms of a name already there.
  defp other_names(name, others, population) do
    nicknames = Map.get(@nicknames, name, [])

    if population < @other_names_from do
      nicknames
    else
      {kept, _seen} =
        others
        |> String.split(",", trim: true)
        |> Enum.reduce({[], MapSet.new([plain(name)])}, fn other, {kept, seen} ->
          folded = plain(other)

          if usable?(other, folded) and not MapSet.member?(seen, folded),
            do: {[other | kept], MapSet.put(seen, folded)},
            else: {kept, seen}
        end)

      nicknames ++ Enum.reverse(kept)
    end
  end

  # Which names are one and the same: without case, accents and apostrophes.
  # Narrower than `Transitmaps.Search.fold/1`, which would drop "Perþ" as
  # another "Perth".
  defp plain(name) do
    name
    |> String.normalize(:nfd)
    |> String.replace(~r/\p{Mn}/u, "")
    |> String.downcase()
    |> String.replace(Map.keys(@letters), &Map.fetch!(@letters, &1))
    |> String.replace(~r/['’ʼ`]/u, "")
  end

  defp usable?(name, folded) do
    String.match?(name, ~r/^[\p{sc=Latin}\p{Mn}\s.'’-]+$/u) and
      length(String.to_charlist(folded)) >= 4 and
      name != String.upcase(name) and not String.match?(name, ~r/^\p{Ll}/u) and
      not String.match?(folded, ~r/ (city|shi|ng|air|oras|siudad|ciudad|gorad|kaupunki)\b/) and
      not String.match?(
        folded,
        ~r/^(gorad|lungsod|siudad|ciudad|dakbayan|gemeente|stadt|city of|comune|muang|kota) /
      )
  end
end
