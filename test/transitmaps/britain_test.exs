defmodule Transitmaps.BritainTest do
  use ExUnit.Case, async: true

  alias Transitmaps.Britain

  test "has the ends of the National Rail network in it" do
    for {place, lon, lat} <- [
          {"London", -0.13, 51.51},
          {"Penzance", -5.53, 50.12},
          {"Dover", 1.31, 51.13},
          {"Lowestoft", 1.75, 52.47},
          {"Berwick-upon-Tweed", -2.01, 55.77},
          {"Thurso", -3.53, 58.59},
          {"Kyle of Lochalsh", -5.71, 57.28},
          {"Stranraer", -5.02, 54.91},
          {"Holyhead", -4.63, 53.31},
          {"Fishguard Harbour", -4.99, 52.01}
        ] do
      assert Britain.contains?(lon, lat), place
    end
  end

  test "leaves out its neighbours" do
    for {place, lon, lat} <- [
          {"Boulogne-sur-Mer", 1.61, 50.73},
          {"Calais", 1.85, 50.95},
          {"Dunkirk", 2.38, 51.04},
          {"Cherbourg", -1.62, 49.64},
          {"Larne", -5.82, 54.85},
          {"Belfast", -5.93, 54.6},
          {"Dublin", -6.26, 53.35},
          {"Douglas", -4.48, 54.15},
          {"New York", -74.0, 40.71}
        ] do
      refute Britain.contains?(lon, lat), place
    end
  end
end
