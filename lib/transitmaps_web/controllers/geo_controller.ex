defmodule TransitmapsWeb.GeoController do
  use TransitmapsWeb, :controller

  import Ecto.Query, only: [from: 2]

  alias Transitmaps.Gtfs
  alias Transitmaps.Gtfs.{Cells, Feed, GeoJsonCache}
  alias Transitmaps.Repo
  alias TransitmapsWeb.CachedResponse

  @empty %{type: "FeatureCollection", features: []}

  # The detail and the cell ride in the kind, so a cache key keeps its
  # {kind, feed, categories} shape for invalidation.
  def routes(conn, params) do
    detail = Gtfs.sanitize_detail(params["detail"])

    case {detail, Cells.parse(params["cell"])} do
      {detail, {_x, _y} = cell} when detail != :low ->
        send_cached_geojson(
          conn,
          {:routes, detail, cell},
          params,
          &Cells.routes(&1, &2, detail, cell)
        )

      {:full, _cell} ->
        send_cached_geojson(conn, :routes, params, &Gtfs.route_feature_collection/2)

      {detail, _cell} ->
        send_cached_geojson(
          conn,
          {:routes, detail},
          params,
          &Gtfs.route_feature_collection(&1, &2, detail)
        )
    end
  end

  def stops(conn, params) do
    case Cells.parse(params["cell"]) do
      nil ->
        send_cached_geojson(conn, :stops, params, &Gtfs.stop_feature_collection/2)

      cell ->
        send_cached_geojson(conn, {:stops, cell}, params, &Cells.stops(&1, &2, cell))
    end
  end

  defp send_cached_geojson(conn, kind, params, builder) do
    categories = Gtfs.sanitize_categories(params["cats"])

    # Only real feeds are cached, so arbitrary query strings can't grow the
    # cache without bound.
    {body, gzipped, etag} =
      case feed_key(kind, params["feed"], categories) do
        {:ok, feed_id, key} ->
          GeoJsonCache.fetch(key, fn -> builder.(categories, feed_id) end)

        :error ->
          GeoJsonCache.fetch({kind, :unknown}, fn -> @empty end)
      end

    CachedResponse.send_json(conn, {body, gzipped, etag})
  end

  # The cache key for a real feed's response. A page load asks for dozens
  # at once, so a cached one is served without asking the database whether
  # its feed exists: that check queued them all behind the connection pool.
  defp feed_key(kind, param, categories) when is_binary(param) do
    with {id, ""} <- Integer.parse(param),
         key = {kind, id, Enum.sort(categories)},
         true <- GeoJsonCache.cached?(key) or Repo.exists?(from f in Feed, where: f.id == ^id) do
      {:ok, id, key}
    else
      _ -> :error
    end
  end

  defp feed_key(_kind, _param, _categories), do: :error
end
