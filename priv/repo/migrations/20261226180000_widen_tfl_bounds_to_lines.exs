defmodule Transitmaps.Repo.Migrations.WidenTflBoundsToLines do
  use Ecto.Migration

  # TfL's box covered its stations' 1st-99th percentile only, so the Central
  # line stopped drawing at Epping and the Elizabeth line at Reading. Its
  # importer now takes in the lines too, but it needs OpenStreetMap's servers,
  # which are often too busy; this does the same for what is already imported.
  def up do
    repo().query!(
      """
      UPDATE feeds f SET
        min_lon = LEAST(f.min_lon, b.min_lon),
        min_lat = LEAST(f.min_lat, b.min_lat),
        max_lon = GREATEST(f.max_lon, b.max_lon),
        max_lat = GREATEST(f.max_lat, b.max_lat)
      FROM (
        SELECT r.feed_id,
          min((p.pt->>0)::float) AS min_lon, min((p.pt->>1)::float) AS min_lat,
          max((p.pt->>0)::float) AS max_lon, max((p.pt->>1)::float) AS max_lat
        FROM routes r
        JOIN feeds t ON t.id = r.feed_id AND t.name = 'tfl'
        CROSS JOIN LATERAL jsonb_array_elements(r.geometry->'coordinates') AS l(line)
        CROSS JOIN LATERAL jsonb_array_elements(l.line) AS p(pt)
        WHERE r.geometry IS NOT NULL
        GROUP BY r.feed_id
      ) b
      WHERE f.id = b.feed_id
      """,
      [],
      timeout: :infinity
    )
  end

  def down, do: :ok
end
