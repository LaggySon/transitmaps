defmodule Transitmaps.Britain do
  @moduledoc """
  Whether a point is in Great Britain, where the railway is National Rail.

  The outline runs through the sea around it, halfway to its neighbours, so
  the coast needs no detail: France, Ireland and the Isle of Man are outside.
  An agency's service area can't tell, being a rectangle: National Rail's has
  Boulogne in it.
  """

  # From the Isles of Scilly up the Channel, round the north, and back down the
  # Irish Sea, as `{longitude, latitude}`.
  @outline [
    {-6.7, 49.8},
    {-1.0, 50.2},
    {0.9, 50.55},
    {1.5, 51.0},
    {2.1, 51.3},
    {2.2, 53.2},
    {0.7, 54.0},
    {-0.8, 55.6},
    {-1.0, 58.0},
    {-0.3, 61.0},
    {-4.0, 61.0},
    {-8.2, 58.6},
    {-8.2, 56.6},
    {-6.8, 55.55},
    {-5.93, 55.25},
    {-5.35, 54.7},
    {-4.0, 54.45},
    {-3.95, 54.0},
    {-5.3, 53.55},
    {-5.3, 52.6},
    {-5.9, 52.0},
    {-5.9, 50.6},
    {-6.7, 50.2}
  ]
  @edges Enum.zip(@outline, tl(@outline) ++ [hd(@outline)])

  @doc "Whether the point at `lon` and `lat` is in Great Britain."
  def contains?(lon, lat) do
    # A line drawn from the point to the east crosses the outline an odd number
    # of times when the point is inside it.
    crossings =
      Enum.count(@edges, fn {{x1, y1}, {x2, y2}} ->
        y1 > lat != y2 > lat and lon < x1 + (lat - y1) / (y2 - y1) * (x2 - x1)
      end)

    rem(crossings, 2) == 1
  end
end
