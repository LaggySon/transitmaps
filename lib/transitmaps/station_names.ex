defmodule Transitmaps.StationNames do
  @moduledoc """
  Decides when two station names mean the same place, and what a marker
  that stands for several stops is called.

  Stations close together are often different places (Times Sq and Bryant
  Park, Bank and Cannon Street), so distance alone can't join them: their
  names have to agree. Feeds spell one station many ways ("NEW YORK PENN
  STATION", "Penn Station"), so names are compared by the words that tell
  one station from another.

  The map compares the same words across agencies
  (`assets/js/station_merge.js`).
  """

  alias Transitmaps.Search

  # Spellings of one word, mapped to one form.
  @aliases %{
    "street" => "st",
    "str" => "st",
    "strasse" => "st",
    "saint" => "st",
    "sankt" => "st",
    "avenue" => "av",
    "ave" => "av",
    "square" => "sq",
    "road" => "rd",
    "place" => "pl",
    "platz" => "pl",
    "park" => "pk",
    "junction" => "jn",
    "jct" => "jn",
    "centre" => "center",
    "ctr" => "center",
    "heights" => "hts",
    "boulevard" => "bd",
    "blvd" => "bd",
    "bvd" => "bd",
    "mount" => "mt",
    "fort" => "ft",
    "point" => "pt",
    "parkway" => "pkwy",
    "highway" => "hwy",
    "centralstation" => "central",
    "centraal" => "central",
    "centrale" => "central",
    "hauptbahnhof" => "hbf"
  }

  # The reverse of `@aliases`: each form's spellings, itself among them.
  @spellings @aliases
             |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
             |> Map.new(fn {form, words} -> {form, [form | Enum.sort(words)]} end)

  # Words that don't tell one station from another.
  @generic MapSet.new(~w(
    station stations stn gare estacion estacio estacao stazione bahnhof bhf bf hbf stop halt
    metro metrorail subway underground tube dlr ell tram tramlink tramway rail railway
    railroad train terminal terminals terminus international intl int platform plat track
    gleis quai voie bay stand entrance exit northbound southbound eastbound westbound nb sb
    eb wb inbound outbound the de du des da do di del della la le les el and und et y of at
    stasjon skysstasjon bussterminal jarnvagsstation resecentrum staziun amtrak sta
    arrival arrivals departure departures
  ))

  # Which part of a station a stop is, not which station: NJ Transit's
  # "Hoboken Terminal Light Rail Station" and "Secaucus Lower Level".
  @part ~r/\b(light rail|(upper|lower) level)\b/u

  # City names a station's name may start with ("London Waterloo").
  @cities [
    "new york",
    "den haag",
    "the hague"
    | ~w(london paris berlin hamburg munchen koln frankfurt amsterdam rotterdam bruxelles
         brussel brussels antwerpen lyon marseille lille madrid barcelona lisboa milano roma
         torino napoli zurich geneve basel bern wien praha budapest kobenhavn stockholm
         goteborg oslo dublin manchester birmingham glasgow edinburgh newcastle boston chicago
         philadelphia washington toronto montreal)
  ]

  @doc """
  A name's words and its words without the city's name, ready to compare
  many times over.
  """
  def key(name) do
    words = words(name)
    %{words: words, core: core(name, words)}
  end

  @doc "The words that tell one station from another, unique and sorted."
  def words(name) when is_binary(name) do
    tokens =
      name
      |> Search.fold()
      |> without_brackets()
      |> String.replace(@part, " ")
      |> String.replace(".", "")
      |> String.replace(~r/^\s*s\s*\+\s*u\b/u, " ")
      |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
      |> Enum.map(&normalize_word/1)

    case Enum.reject(tokens, &MapSet.member?(@generic, &1)) do
      [] -> tokens
      kept -> kept
    end
    |> Enum.uniq()
    |> Enum.sort()
  end

  def words(_name), do: []

  @doc "The other ways of writing `word`, a folded one: \"st\" is \"street\" and \"saint\"."
  def spellings(word) do
    form = Map.get(@aliases, word, word)
    Map.get(@spellings, form, [word]) -- [word]
  end

  @doc "`words/1` without the name of the city, unless nothing else is left."
  def core(name), do: core(name, words(name))

  defp core(name, words) when is_binary(name) do
    text = " " <> String.replace(Search.fold(name), ~r/[^\p{L}\p{N}]+/u, " ") <> " "

    city_words =
      @cities
      |> Enum.filter(&String.contains?(text, " #{&1} "))
      |> Enum.flat_map(&String.split/1)

    case Enum.reject(words, &(&1 in city_words)) do
      [] -> words
      left -> left
    end
  end

  defp core(_name, words), do: words

  @doc "Whether two names (or their `key/1`s) are one station's."
  def same?(a, b) do
    a = to_key(a)
    b = to_key(b)
    a.words != [] and b.words != [] and (a.words == b.words or a.core == b.core)
  end

  @doc "Whether name `a` says everything name `b` says."
  def covers?(a, b) do
    a = to_key(a)
    b = to_key(b)
    b.words != [] and (subset?(b.words, a.words) or subset?(b.core, a.core))
  end

  defp to_key(%{words: _words, core: _core} = key), do: key
  defp to_key(name), do: key(name)

  defp subset?(part, whole), do: Enum.all?(part, &(&1 in whole))

  # What feeds add to a station's name that its signs leave out: TfL's East
  # London Line code and city, Amtrak's own name, and the parts of
  # NJ Transit's stations.
  @additions [
    ~r/\s+ELL$/u,
    ~r/\s+\(London\)$/u,
    ~r/\s+Amtrak(\s+Sta(tion)?)?$/u,
    ~r/\s+Light Rail\s+(Sta(tion)?|Arrival|Departure)$/iu,
    ~r/\s+(Upper|Lower) Level$/iu
  ]

  @doc "A name as it is shown."
  def display(name) when is_binary(name) do
    @additions
    |> Enum.reduce(name, &String.replace(&2, &1, ""))
    |> title_case_shouting()
    |> String.trim()
  end

  def display(name), do: name

  @doc """
  The name of a marker standing for `entries`, each a stop's
  `%{name, lines}`: its name and how many lines it has.

  The names that mean the same as the one covering the others are the
  candidates, and the plainest wins: "Waterloo" over "London Waterloo".
  """
  def label(entries) do
    entries =
      for %{name: name} = entry <- entries, is_binary(name) do
        Map.put_new_lazy(entry, :key, fn -> key(name) end)
      end

    case entries do
      [] ->
        nil

      _ ->
        hub = hub(entries)

        best =
          entries
          |> Enum.filter(&(&1 == hub or same?(&1.key, hub.key)))
          |> Enum.min_by(&plainness/1)

        joined? = entries |> Enum.uniq_by(& &1.name) |> length() > 1

        best.name
        |> drop_trailing_bracket(joined?)
        |> display()
    end
  end

  @doc "The entry, each with a `:key`, whose name covers the others'."
  def hub(entries) do
    Enum.reduce(entries, fn entry, hub ->
      if covers?(entry.key, hub.key) and not covers?(hub.key, entry.key), do: entry, else: hub
    end)
  end

  defp plainness(%{name: name, lines: lines, key: key}) do
    {length(key.words), String.contains?(name, ["(", "["]), -lines, -String.length(name), name}
  end

  # "Edgware Road (Bakerloo)" and "Edgware Road (Circle Line)" are together
  # just "Edgware Road".
  defp drop_trailing_bracket(name, false), do: name

  defp drop_trailing_bracket(name, true) do
    case String.replace(name, ~r/\s*[(\[][^()\[\]]*[)\]]\s*$/u, "") do
      "" -> name
      shorter -> shorter
    end
  end

  # A name written all in capitals: one word or more too long to be an
  # abbreviation ("NEWARK", "GLEN ROCK").
  defp title_case_shouting(name) do
    if Regex.match?(~r/\p{Lu}{5}|\p{Lu}{4}\P{L}+\p{Lu}{2}|\p{Lu}{2}\P{L}+\p{Lu}{4}/u, name) and
         not Regex.match?(~r/\p{Ll}/u, name) do
      name
      |> String.downcase()
      |> then(
        &Regex.replace(~r/(^|[\s\-\/(.])(\p{L})/u, &1, fn _all, before, letter ->
          before <> String.upcase(letter)
        end)
      )
    else
      name
    end
  end

  # A note in brackets ("(Berlin)") says where, not which; a name that is
  # nothing but a note keeps it.
  defp without_brackets(text) do
    bare = String.replace(text, ~r/\([^)]*\)|\[[^\]]*\]/u, " ")
    if Regex.match?(~r/[\p{L}\p{N}]/u, bare), do: bare, else: text
  end

  # "33rd" is "33", and a German street is one however it is written.
  defp normalize_word(word) do
    word =
      word
      |> String.replace(~r/^(\d+)(st|nd|rd|th)$/u, "\\1")
      |> String.replace(~r/^(.{3,})(strasse|str)$/u, "\\1st")

    Map.get(@aliases, word, word)
  end
end
