defmodule Transitmaps.Search do
  @moduledoc """
  How the search matches and scores text: cities, stations, lines, the feed
  catalog and the regional packs.

  Matching ignores case, accents and apostrophes ("kings cross" finds "King's
  Cross", "zurich" finds "Zürich") and knows the usual other spellings ("x"
  for "cross", "42nd street" for "42 St"). Every word of the query has to
  match somewhere, and words that match whole score better than those that
  only start a word, which score better than those that only sit inside one
  ("paris" in "Parish").
  """

  import Bitwise

  alias Transitmaps.StationNames

  # Spellings that mean the same to someone searching, beyond those that make
  # two station names one.
  @pairs [
    {"cross", "x"},
    {"international", "intl"},
    {"station", "stn"},
    {"terminal", "term"}
  ]
  @paired Map.new(@pairs ++ Enum.map(@pairs, fn {a, b} -> {b, a} end))

  # Letters that carry no separate accent, spelled the way they are typed.
  @letters %{
    "ß" => "ss",
    "ø" => "o",
    "ł" => "l",
    "æ" => "ae",
    "œ" => "oe",
    "đ" => "d",
    "ı" => "i",
    "þ" => "th"
  }

  @doc "The query's words, folded for matching."
  def words(query) when is_binary(query), do: query |> fold() |> split()
  def words(_query), do: []

  @doc "Lowercase, without accents and apostrophes."
  def fold(text) do
    if ascii?(text), do: fold_ascii(text, ""), else: fold_accented(text)
  end

  # Most text is plain ASCII, folded and split letter by letter: tens of
  # thousands of names would feel the patterns that the rest needs.
  defp fold_ascii(<<c, rest::binary>>, folded) when c in ?A..?Z,
    do: fold_ascii(rest, <<folded::binary, c + 32>>)

  defp fold_ascii(<<c, rest::binary>>, folded) when c in [?', ?`], do: fold_ascii(rest, folded)

  defp fold_ascii(<<c, rest::binary>>, folded), do: fold_ascii(rest, <<folded::binary, c>>)
  defp fold_ascii("", folded), do: folded

  defp fold_accented(text) do
    text
    |> String.normalize(:nfd)
    |> String.replace(pattern(:marks), "")
    |> String.downcase()
    |> String.replace(Map.keys(@letters), &Map.fetch!(@letters, &1))
  end

  # Written in the code, a regular expression would be compiled each time it
  # is used.
  defp pattern(name) do
    case :persistent_term.get({__MODULE__, name}, nil) do
      nil ->
        pattern = compile(name)
        :persistent_term.put({__MODULE__, name}, pattern)
        pattern

      pattern ->
        pattern
    end
  end

  defp compile(:marks), do: Regex.compile!("[\\p{Mn}'’‘`´ʼ]", "u")
  defp compile(:between_words), do: Regex.compile!("[^\\p{L}\\p{N}]+", "u")

  defp ascii?(<<c, rest::binary>>) when c < 128, do: ascii?(rest)
  defp ascii?(rest), do: rest == ""

  @doc "The words of a folded text."
  def split(folded) do
    if ascii?(folded),
      do: split_ascii(folded, "", []),
      else: String.split(folded, pattern(:between_words), trim: true)
  end

  defp split_ascii(<<c, rest::binary>>, word, words)
       when c in ?a..?z or c in ?0..?9 or c in ?A..?Z,
       do: split_ascii(rest, <<word::binary, c>>, words)

  defp split_ascii("", "", words), do: Enum.reverse(words)
  defp split_ascii("", word, words), do: Enum.reverse([word | words])
  defp split_ascii(<<_, rest::binary>>, "", words), do: split_ascii(rest, "", words)
  defp split_ascii(<<_, rest::binary>>, word, words), do: split_ascii(rest, "", [word | words])

  @doc """
  What a search needs to know about something, to keep alongside it: `name`
  is its name or all of them, `other` what describes it (its city, its
  operator), where nils are left out.
  """
  def index(name, other \\ []) do
    phrases = name |> List.wrap() |> Enum.reject(&is_nil/1) |> Enum.map(&words/1)
    names = phrases |> Enum.concat() |> Enum.uniq()
    spelled = other_spellings(names)
    described = other |> Enum.reject(&is_nil/1) |> Enum.flat_map(&words/1)
    described = Enum.uniq(described ++ other_spellings(described))

    %{
      name: names,
      letters: Enum.map(names, &{&1, letters(&1)}),
      spelled: spelled,
      other: described,
      text: Enum.join(names ++ spelled ++ described, " "),
      phrases: phrases |> Enum.map(&Enum.join(&1, " ")) |> Enum.uniq()
    }
  end

  defp other_spellings(words) do
    words |> Enum.flat_map(&spellings/1) |> Enum.uniq() |> Kernel.--(words)
  end

  defp spellings(word) do
    paired = List.wrap(@paired[word])
    paired ++ StationNames.spellings(word) ++ number_spellings(word)
  end

  # "42" is also "42nd", and "5th" is also "5".
  defp number_spellings(<<digit, _::binary>> = word) when digit in ?0..?9 do
    case Integer.parse(word) do
      {number, ""} -> [word <> ordinal_suffix(number)]
      {number, suffix} when suffix in ~w(st nd rd th) -> [Integer.to_string(number)]
      _ -> []
    end
  end

  defp number_spellings(_word), do: []

  defp ordinal_suffix(number) when rem(number, 100) in 11..13, do: "th"

  defp ordinal_suffix(number) do
    case rem(number, 10) do
      1 -> "st"
      2 -> "nd"
      3 -> "rd"
      _ -> "th"
    end
  end

  @doc """
  How well the query's words match something's `index/2`, or nil when they
  don't. Lower is better: the sum over the words of

    * 0 — a word of the name
    * 1 — another spelling of a word of the name, or a word of the rest
    * 2 — the start of a word of the name
    * 3 — the start of another spelling, or of a word of the rest
    * 4 — inside a word of the name or of the rest (three letters or more)

  Every word has to match, and at least one of them the name. With `fuzzy:
  true`, a word that matches nothing may still match a word of the name with a
  slip: 5 or 6, or 7 or 8 for a slip in the start of one.
  """
  def score(words, index, opts \\ [])

  def score([], _index, _opts), do: nil

  def score(words, index, opts), do: score_prepared(prepare(words, opts), index)

  @doc """
  `score/3` over many things at once, `index_of` giving each one's index:
  `{score, entry}` for those that match. There are tens of thousands to look
  through, so what the words alone decide is worked out once.
  """
  def scored(words, entries, index_of, opts \\ [])

  def scored([], _entries, _index_of, _opts), do: []

  def scored(words, entries, index_of, opts) do
    query = prepare(words, opts)

    for entry <- entries,
        score <- [score_prepared(query, index_of.(entry))],
        score != nil,
        do: {score, entry}
  end

  # The words ready to match, one said twice only once: each with its compiled
  # pattern, the edits a slip in it may take (none unless asked for, and never
  # in a number: 42 St is not 43 St), its letters, and how many bytes the
  # shortest name has that those edits can reach. An edit takes away a letter
  # at most, which is up to four bytes outside ASCII.
  defp prepare(words, opts) do
    fuzzy? = Keyword.get(opts, :fuzzy, false)

    for word <- Enum.uniq(words) do
      length = String.length(word)

      allowed =
        cond do
          not fuzzy? or length < 4 or String.match?(word, ~r/\p{N}/u) -> 0
          length < 8 -> 1
          true -> 2
        end

      %{
        word: word,
        pattern: :binary.compile_pattern(word),
        length: length,
        allowed: allowed,
        letters: letters(word),
        shortest: byte_size(word) - allowed * if(ascii?(word), do: 1, else: 4)
      }
    end
  end

  # The joined text rules most things out at once, unless a slip could still
  # match.
  defp score_prepared(query, index) do
    if Enum.all?(query, &(&1.allowed > 0 or contains?(index, &1))),
      do: sum(query, index, 0, false)
  end

  defp contains?(index, %{pattern: pattern}), do: :binary.match(index.text, pattern) != :nomatch

  defp sum([], _index, total, named?), do: if(named?, do: total)

  defp sum([wanted | rest], index, total, named?) do
    found = contains?(index, wanted) && word_score(wanted.word, index)

    case found || slip_score(wanted, index.letters) do
      {score, names?} -> sum(rest, index, total + score, named? or names?)
      nil -> nil
    end
  end

  # A word's best score, and whether it matches the name at all.
  defp word_score(word, index) do
    cond do
      word in index.name -> {0, true}
      word in index.spelled -> {1, true}
      word in index.other -> {1, named?(word, index)}
      starts?(index.name, word) -> {2, true}
      starts?(index.spelled, word) -> {3, true}
      starts?(index.other, word) -> {3, named?(word, index)}
      String.length(word) < 3 -> nil
      inside?(index.name, word) -> {4, true}
      inside?(index.other, word) -> {4, false}
      true -> nil
    end
  end

  defp named?(word, index) do
    starts?(index.name, word) or starts?(index.spelled, word) or
      (String.length(word) >= 3 and inside?(index.name, word))
  end

  defp starts?(words, start), do: Enum.any?(words, &String.starts_with?(&1, start))
  defp inside?(words, part), do: Enum.any?(words, &String.contains?(&1, part))

  defp slip_score(%{allowed: 0}, _names), do: nil

  defp slip_score(%{word: word, allowed: allowed, letters: wanted} = query, names) do
    # Each edit can bring in at most one letter a name doesn't have, which
    # rules out nearly every name before any edits are tried.
    close =
      for {name, has} <- names,
          byte_size(name) >= query.shortest and at_most?(wanted &&& bnot(has), allowed),
          do: name

    cond do
      edits = fewest_edits(close, word, allowed, false) -> {5 + edits, true}
      query.length < 5 -> nil
      edits = fewest_edits(close, word, allowed, true) -> {7 + edits, true}
      true -> nil
    end
  end

  # The letters in a word, a bit for each.
  defp letters(word),
    do: word |> String.to_charlist() |> Enum.reduce(0, &(1 <<< rem(&1, 58) ||| &2))

  defp at_most?(bits, 0), do: bits == 0
  defp at_most?(bits, count), do: at_most?(bits &&& bits - 1, count - 1)

  defp fewest_edits(names, word, allowed, start?) do
    names
    |> Enum.map(&edits(word, &1, allowed, start?))
    |> Enum.reject(&is_nil/1)
    |> Enum.min(fn -> nil end)
  end

  # How many edits turn `a` into `b` (or into the start of `b`), or nil when
  # more than `left`. An edit is a letter added, missing or wrong, or two
  # neighbours swapped.
  defp edits(<<c::utf8, a::binary>>, <<c::utf8, b::binary>>, left, start?),
    do: edits(a, b, left, start?)

  defp edits("", _b, _left, true), do: 0
  defp edits("", b, left, false), do: up_to(String.length(b), left)
  defp edits(a, "", left, _start?), do: up_to(String.length(a), left)
  defp edits(_a, _b, 0, _start?), do: nil

  defp edits(a, b, left, start?) do
    <<x::utf8, a_rest::binary>> = a
    <<y::utf8, b_rest::binary>> = b

    swapped =
      case {a_rest, b_rest} do
        {<<^y::utf8, a_after::binary>>, <<^x::utf8, b_after::binary>>} ->
          edits(a_after, b_after, left - 1, start?)

        _ ->
          nil
      end

    [
      swapped,
      edits(a_rest, b_rest, left - 1, start?),
      edits(a_rest, b, left - 1, start?),
      edits(a, b_rest, left - 1, start?)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.min(fn -> nil end)
    |> case do
      nil -> nil
      fewest -> fewest + 1
    end
  end

  defp up_to(count, limit), do: if(count <= limit, do: count)

  @doc "Whether the query is exactly one of the names."
  def whole?(words, index), do: Enum.join(words, " ") in index.phrases
end
