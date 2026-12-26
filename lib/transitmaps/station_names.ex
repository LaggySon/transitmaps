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
    "sainte" => "st",
    "ste" => "st",
    "sankt" => "st",
    "san" => "s",
    "santa" => "s",
    "santo" => "s",
    "sao" => "s",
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
    "hauptbahnhof" => "hbf",
    "nordbahnhof" => "nord",
    "ostbahnhof" => "ost",
    "sudbahnhof" => "sud",
    "westbahnhof" => "west",
    "hlavni" => "hl",
    "nadrazi" => "n",
    "nad" => "n"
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
    arrival arrivals departure departures zast zastavka
  ))

  # Which part of a station a stop is, not which station: NJ Transit's
  # "Hoboken Terminal Light Rail Station" and "Secaucus Lower Level", and a
  # German stop's "Gleis 2".
  @part ~r/\b(light rail|(upper|lower) level)\b/u
  @platform ~r{[\s,/(-]+(Bereich\s+)?(Gleis|Platform|Voie|Quai|Spår|Spor|Perron|Peron|Binario)\s*\d+[a-z]?(\s*[/+]\s*\d+[a-z]?)?\)?$}iu

  # City names a station's name may start with ("London Waterloo"), in the
  # form `words/1` leaves them.
  @cities MapSet.new(~w(
    london paris berlin hamburg munchen koln frankfurt amsterdam rotterdam hagu bruxelles
    brussel brussels antwerpen lyon marseille lille madrid barcelona lisboa milano roma torino
    napoli zurich geneve basel bern wien praha budapest kobenhavn stockholm goteborg oslo
    dublin manchester birmingham glasgow edinburgh newcastle boston chicago philadelphia
    washington toronto montreal
  ))
  @long_cities [~w(new york), ~w(den haag)]

  @digits Enum.map(0..9, &Integer.to_string/1)

  # A regular expression is compiled each time it is used, which costs far
  # more than looking for text that most names don't have, and there are tens
  # of thousands of names. A macro, so that it isn't even built for those.
  defmacrop replace_if(text, sign, pattern, replacement) do
    quote do
      text = unquote(text)

      if String.contains?(text, unquote(sign)),
        do: String.replace(text, unquote(pattern), unquote(replacement)),
        else: text
    end
  end

  @doc """
  A name's words and its words without the city's name, ready to compare
  many times over.
  """
  def key(name) do
    words = words(name)
    %{words: words, core: without_city(words)}
  end

  @doc "The words that tell one station from another, unique and sorted."
  def words(name) when is_binary(name) do
    tokens =
      name
      |> replace_if(@digits, @platform, "")
      |> Search.fold()
      |> without_brackets()
      |> replace_if(["light rail", "upper level", "lower level"], @part, " ")
      # "U.S." is one word, "S.Nazzaro" two.
      |> replace_if(".", ~r/\b(\p{L})\.(?=\p{L}\b)/u, "\\1")
      |> replace_if("+", ~r/^\s*s\s*\+\s*u\b/u, " ")
      |> Search.split()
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
  def core(name), do: name |> words() |> without_city()

  defp without_city(words) do
    long = @long_cities |> Enum.filter(&subset?(&1, words)) |> Enum.concat()

    case Enum.reject(words, &(MapSet.member?(@cities, &1) or &1 in long)) do
      [] -> words
      left -> left
    end
  end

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

  # Some agencies write the town before each of its stops, and so twice
  # where the stop is called after it: "Büchen, Büchen", "Elend Elend Gleis
  # 2". Without the comma or the track it can be a name: "Wagga Wagga".
  @town_twice ~r/^(.{3,}?)(,\s+\1$|\s+\1(?=\s(.*\s)?Gleis\s*\d))/u

  @doc """
  A name as it is shown: without what feeds add to it that the station's
  signs leave out, and not in capitals.
  """
  def display(name) when is_binary(name) do
    name
    |> replace_if([",", "Gleis"], @town_twice, "\\1")
    # The state of New York's Moynihan Train Hall.
    |> replace_if("Moynihan", ~r/^Ny\s+(?=Moynihan)/u, "")
    # TfL's East London Line code and city.
    |> replace_if("ELL", ~r/\s+ELL$/u, "")
    |> replace_if("(London)", ~r/\s+\(London\)$/u, "")
    |> replace_if("Amtrak", ~r/\s+Amtrak(\s+Sta(tion)?)?$/u, "")
    # NJ Transit's parts of a station.
    |> replace_if(
      ~w(Light LIGHT light),
      ~r/\s+Light Rail\s+(Sta(tion)?|Arrival|Departure)$/iu,
      ""
    )
    |> replace_if(~w(Level LEVEL level), ~r/\s+(Upper|Lower) Level$/iu, "")
    # Cut off inside a note: "Northumberland Park (Tyne & Wear".
    |> replace_if("(", ~r/\s+\([^)]*$/u, "")
    |> replace_if(@digits, @platform, "")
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

  # What stays in capitals in a name written all in capitals.
  @abbreviations ~w(HBLR JFK MLK NJ NY TGV)

  # A name written all in capitals: one word or more too long to be an
  # abbreviation ("NEWARK", "GLEN ROCK").
  defp title_case_shouting(name) do
    if String.upcase(name) == name and
         Regex.match?(~r/\p{Lu}{5}|\p{Lu}{4}\P{L}+\p{Lu}{2}|\p{Lu}{2}\P{L}+\p{Lu}{4}/u, name) do
      # Not a new word after a number or an apostrophe: "22ND", "L'EST".
      Regex.replace(~r/([\d'’]?)(\p{L}+)/u, name, fn
        _all, "", word when word in @abbreviations -> word
        _all, "", word -> String.capitalize(word)
        _all, before, word -> before <> String.downcase(word)
      end)
    else
      name
    end
  end

  # A note in brackets ("(Berlin)") says where, not which; a name that is
  # nothing but a note keeps it.
  defp without_brackets(text) do
    bare = replace_if(text, ["(", "["], ~r/\([^)]*\)|\[[^\]]*\]/u, " ")
    if bare == text or Regex.match?(~r/[\p{L}\p{N}]/u, bare), do: bare, else: text
  end

  # "33rd" is "33", and a German street is one however it is written.
  defp normalize_word(<<digit, _rest::binary>> = word) when digit in ?0..?9,
    do: String.replace(word, ~r/^(\d+)(st|nd|rd|th)$/u, "\\1")

  defp normalize_word(word) do
    @aliases
    |> Map.get(word, word)
    |> String.replace_suffix("strasse", "st")
    |> String.replace_suffix("str", "st")
    |> plain_vowels()
  end

  # "Kitzbuehel" is "Kitzbühel", which folds to "Kitzbuhel".
  defp plain_vowels(text),
    do: String.replace(text, ~w(ae oe ue), fn <<vowel, _e>> -> <<vowel>> end)
end
