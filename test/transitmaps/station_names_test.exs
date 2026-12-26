defmodule Transitmaps.StationNamesTest do
  use ExUnit.Case, async: true

  alias Transitmaps.StationNames

  describe "same?/2" do
    for {a, b} <- [
          {"London Waterloo", "Waterloo"},
          {"NEW YORK PENN STATION", "Penn Station"},
          {"King's Cross", "Kings Cross"},
          {"Grand Central Terminal", "Grand Central"},
          {"St Pancras", "Saint Pancras"},
          {"Châtelet", "Chatelet"},
          {"33rd Street", "33 St"},
          {"Stratford (London)", "Stratford"},
          {"Yonkers Amtrak Station", "Yonkers"},
          {"HOBOKEN TERMINAL LIGHT RAIL STATION", "HOBOKEN"},
          {"SECAUCUS UPPER LEVEL", "SECAUCUS LOWER LEVEL"},
          {"Wernigerode Drängetal Gleis 1", "Wernigerode Drängetal Gleis 2"},
          {"Alexanderplatz Bhf (Berlin)", "S+U Alexanderplatz (Berlin)"},
          {"S.Nazzaro", "S. Nazzaro"},
          {"Venezia Santa Lucia", "Venezia S. Lucia"},
          {"U.S. Capitol", "US Capitol"},
          {"Sainte-Cécile-d'Andorge", "Ste-Cécile-d'Andorge"},
          {"München Ostbahnhof", "Muenchen Ost"},
          {"St.Poelten Hbf", "St. Pölten Hauptbahnhof"},
          {"Praha hl.n.", "Praha hlavní nádraží"}
        ] do
      test "#{a} is #{b}" do
        assert StationNames.same?(unquote(a), unquote(b))
        assert StationNames.same?(unquote(b), unquote(a))
      end
    end

    for {a, b} <- [
          {"Times Sq-42 St", "42 St-Bryant Pk"},
          {"Bank", "Cannon Street"},
          {"Bank", "Monument"},
          {"Queens Plaza", "Queensboro Plaza"},
          {"Heathrow Terminal 4", "Heathrow Terminal 5"},
          {"14 St", "23 St"}
        ] do
      test "#{a} stays apart from #{b}" do
        refute StationNames.same?(unquote(a), unquote(b))
        refute StationNames.covers?(unquote(a), unquote(b))
        refute StationNames.covers?(unquote(b), unquote(a))
      end
    end

    test "a stop without a name is no other stop" do
      refute StationNames.same?(nil, nil)
      refute StationNames.covers?("Bank", nil)
    end
  end

  describe "covers?/2" do
    for {a, b} <- [
          {"King's Cross & St Pancras International", "London Kings Cross"},
          {"King's Cross & St Pancras International", "St-Pancras-International"},
          {"Grand Central-42 St", "Grand Central"},
          {"61 St-Woodside", "Woodside"},
          {"London Waterloo East", "Waterloo"}
        ] do
      test "#{a} covers #{b}, but is not it" do
        assert StationNames.covers?(unquote(a), unquote(b))
        refute StationNames.covers?(unquote(b), unquote(a))
        refute StationNames.same?(unquote(a), unquote(b))
      end
    end
  end

  describe "display/1" do
    test "drops TfL's East London Line code and the city TfL adds" do
      assert StationNames.display("Canada Water ELL") == "Canada Water"
      assert StationNames.display("Stratford (London)") == "Stratford"
      assert StationNames.display("Edgware Road (Bakerloo)") == "Edgware Road (Bakerloo)"
    end

    test "drops which part of the station a stop is" do
      assert StationNames.display("2ND STREET LIGHT RAIL STATION") == "2nd Street"

      assert StationNames.display("PENNSAUKEN TRANSIT CENTER LIGHT RAIL STA") ==
               "Pennsauken Transit Center"

      assert StationNames.display("SECAUCUS LOWER LEVEL") == "Secaucus"
      assert StationNames.display("Wernigerode Drängetal Gleis 1") == "Wernigerode Drängetal"

      assert StationNames.display("Immenhausen Bahnhof, Bereich Gleis 7/8") ==
               "Immenhausen Bahnhof"

      assert StationNames.display("Heathrow Terminal 4") == "Heathrow Terminal 4"
    end

    test "says a town once" do
      assert StationNames.display("Elend Elend Gleis 2") == "Elend"
      assert StationNames.display("Büchen, Büchen") == "Büchen"

      assert StationNames.display("Wernigerode Wernigerode Westerntor Gleis 1") ==
               "Wernigerode Westerntor"

      assert StationNames.display("Baden Baden-Oos") == "Baden Baden-Oos"
      assert StationNames.display("Wagga Wagga") == "Wagga Wagga"
      assert StationNames.display("Woy Woy") == "Woy Woy"
    end

    test "drops a note that was cut off" do
      assert StationNames.display("Northumberland Park (Tyne & Wear") == "Northumberland Park"
      assert StationNames.display("Newark (Delaware)") == "Newark (Delaware)"
    end

    test "drops Amtrak's own name" do
      assert StationNames.display("Yonkers Amtrak Station") == "Yonkers"
      assert StationNames.display("Alpine Amtrak") == "Alpine"
      assert StationNames.display("Barstow Amtrak Bus Stop") == "Barstow Amtrak Bus Stop"
    end

    test "drops the state before New York's train hall" do
      assert StationNames.display("Ny Moynihan Train Hall At Penn Station") ==
               "Moynihan Train Hall At Penn Station"

      assert StationNames.display("Ny Ellebjerg") == "Ny Ellebjerg"
    end

    test "writes a name in capitals in title case" do
      assert StationNames.display("NEWARK PENN STATION") == "Newark Penn Station"
      assert StationNames.display("GLEN ROCK MAIN LINE") == "Glen Rock Main Line"
      assert StationNames.display("KÖLN HBF") == "Köln Hbf"
      assert StationNames.display("22ND STREET LIGHT RAIL STATION") == "22nd Street"
      assert StationNames.display("PARIS GARE DE L'EST") == "Paris Gare De L'est"
      assert StationNames.display("MIDDLETOWN NY") == "Middletown NY"
      assert StationNames.display("MLK DRIVE LIGHT RAIL STATION") == "MLK Drive"
      # Too short to be a name in capitals: an abbreviation.
      assert StationNames.display("EWR") == "EWR"
      assert StationNames.display("UMBC") == "UMBC"
    end
  end

  describe "label/1" do
    test "takes the plainest name of those that mean the same" do
      assert label([{"London Waterloo", 4}, {"Waterloo", 1}]) == "Waterloo"
      assert label([{"Waterloo (Jubilee)", 4}, {"Waterloo", 1}]) == "Waterloo"
    end

    test "keeps the name that says more than the others" do
      assert label([{"Grand Central", 9}, {"Grand Central-42 St", 3}]) == "Grand Central-42 St"
    end

    test "drops a bracket when different names were joined" do
      assert label([{"Edgware Road (Bakerloo)", 1}, {"Edgware Road (Circle Line)", 2}]) ==
               "Edgware Road"

      assert label([{"Edgware Road (Bakerloo)", 1}]) == "Edgware Road (Bakerloo)"
    end

    test "has nothing to call stops without names" do
      assert label([{nil, 1}]) == nil
    end
  end

  defp label(entries),
    do:
      entries
      |> Enum.map(fn {name, lines} -> %{name: name, lines: lines} end)
      |> StationNames.label()
end
