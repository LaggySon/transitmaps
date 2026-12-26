defmodule TransitmapsWeb.LineController do
  use TransitmapsWeb, :controller

  alias Transitmaps.Gtfs.GeoJsonCache
  alias Transitmaps.LineStops
  alias TransitmapsWeb.CachedResponse

  @doc """
  `/api/line?feed=12&category=metro&agency=…&name=…&color=%23EB6800`: where a
  drawn line ends and which stations it calls at (see
  `Transitmaps.LineStops.show/2`). The parameters are the feed and the
  line's properties on the map.
  """
  def show(conn, params) do
    with {feed_id, ""} when feed_id > 0 <- Integer.parse(string(params["feed"]) || ""),
         %{"category" => category, "agency" => agency, "name" => name, "color" => color} <- params,
         true <- Enum.all?([category, agency, name, color], &string/1) do
      line = %{category: category, agency: agency, name: name, color: color}
      key = {{:line, agency, name, color}, feed_id, [category]}

      # Only a line that exists is kept, so arbitrary query strings can't
      # grow the cache.
      case GeoJsonCache.fetch(key, fn -> build(feed_id, line) end) do
        :gone -> conn |> put_status(:not_found) |> json(%{error: "Line #{name} not found."})
        entry -> CachedResponse.send_json(conn, entry)
      end
    else
      _ ->
        conn
        |> put_status(:bad_request)
        |> json(%{
          error: "Name the line as feed=12&category=metro&agency=MTA&name=A&color=%23EB6800."
        })
    end
  end

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: nil

  defp build(feed_id, line) do
    case LineStops.look_up(feed_id, line) do
      {:ok, result, true} -> result
      {:ok, result, false} -> {:unkept, result}
      {:error, :not_found} -> :gone
    end
  end
end
