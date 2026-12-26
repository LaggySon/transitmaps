defmodule Transitmaps.Gtfs.Stop do
  use Ecto.Schema

  schema "stops" do
    field :stop_id, :string
    field :name, :string
    field :lat, :float
    field :lon, :float
    field :location_type, :integer
    # The station's own time zone; nil for its feed's.
    field :timezone, :string
    field :categories, {:array, :string}
    field :lines, {:array, :map}, default: []
    # The stops under a merged station marker that have departures to list.
    field :departure_ids, {:array, :integer}, virtual: true, default: []
    # A station marker's stations' names, and the words of the one covering
    # the others (`Transitmaps.StationNames`).
    field :names, {:array, :string}, virtual: true
    field :words, :string, virtual: true
    field :core, :string, virtual: true

    belongs_to :feed, Transitmaps.Gtfs.Feed

    timestamps(type: :utc_datetime)
  end
end
