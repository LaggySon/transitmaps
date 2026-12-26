defmodule Transitmaps.SearchTest do
  use ExUnit.Case, async: true

  alias Transitmaps.Search

  defp score(query, name, other \\ [], opts \\ []),
    do: Search.score(Search.words(query), Search.index(name, other), opts)

  test "ignores case and accents" do
    name = ["Île-de-France Mobilités", "Paris, France"]

    assert score("ile de france", name)
    assert score("MOBILITES", name)
    assert score("zurich", "Zürich")
    assert score("kobenhavn", "København H")
    assert score("lodz", "Łódź Fabryczna")
    refute score("lyon", name)
    refute score("  ", name)
  end

  test "ignores apostrophes without splitting the word" do
    for query <- ["King's Cross", "Kings Cross", "king’s cross"] do
      assert score(query, "London King's Cross") == 0
      assert score(query, "London Kings Cross") == 0
    end
  end

  test "ranks whole words above word starts above anything inside a word" do
    assert score("paris", ["Île-de-France Mobilités", "Paris, France"]) == 0
    assert score("paris", "Parisian Lines") == 2
    assert score("paris", "St. Bernard Parish") == 2
    assert score("paris", "Comparison Transit") == 4
    refute score("ar", "Comparison Transit")
  end

  test "knows other spellings" do
    assert score("kings x", "King's Cross") == 1
    assert score("42nd street", "42 St") == 2
    assert score("42 st", "42nd Street") == 2
    assert score("bryant park", "42 St-Bryant Pk") == 1
    assert score("saint pancras", "St Pancras International") == 1
    assert score("st pancras", "St Pancras International") == 0
    assert score("st pancras", "Saint Pancras") == 1
  end

  test "lets the city or operator narrow a name, but not stand for it" do
    assert score("victoria manchester", "Victoria", ["Manchester, United Kingdom"]) == 1
    refute score("manchester", "Victoria", ["Manchester, United Kingdom"])
    refute score("line", "Northern", ["line", nil])
  end

  test "offers close spellings only when asked" do
    refute score("picadilly", "Piccadilly Circus")
    assert score("picadilly", "Piccadilly Circus", [], fuzzy: true) == 6
    refute score("leicster", "Leicester Square")
    assert score("leicster", "Leicester Square", [], fuzzy: true) == 6
    assert score("piccadlly", "Piccadilly", [], fuzzy: true) == 6
    assert score("picadil", "Piccadilly", [], fuzzy: true) == 8
    assert score("wetsminster", "Westminster", [], fuzzy: true) == 6
    refute score("bnak", "Bond Street", [], fuzzy: true)
    assert score("bnak", "Bank", [], fuzzy: true) == 6
    # Letters of two and three bytes.
    assert score("москваа", "Москва", [], fuzzy: true) == 6
    assert score("東京地下鉄鉄", "東京地下鉄", [], fuzzy: true) == 6
    refute score("москва", "Омск", [], fuzzy: true)
  end

  test "counts a word said twice once" do
    assert score("paris paris parisian", "Parisian Lines") ==
             score("paris parisian", "Parisian Lines")

    assert Search.whole?(Search.words("baden baden"), Search.index("Baden-Baden"))
  end

  test "never takes one number for another" do
    refute score("42", "43 St", [], fuzzy: true)
    refute score("1234", "1235", [], fuzzy: true)
  end

  test "tells a whole name from part of one" do
    assert Search.whole?(Search.words("bank"), Search.index("Bank"))
    assert Search.whole?(Search.words("kings cross"), Search.index(["X", "King's Cross"]))
    refute Search.whole?(Search.words("bank"), Search.index("Bank Street"))
  end
end
