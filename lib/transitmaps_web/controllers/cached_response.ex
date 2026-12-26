defmodule TransitmapsWeb.CachedResponse do
  @moduledoc """
  Sends a JSON response from `Transitmaps.Gtfs.GeoJsonCache`, gzipped where
  the visitor takes it, or a 304 where they already have it.
  """

  import Plug.Conn

  @doc "Sends the cached `{body, gzipped_body, etag}`."
  def send_json(conn, {body, gzipped, etag}) do
    conn =
      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("etag", etag)
      |> put_resp_header("cache-control", "public, max-age=300")
      |> put_resp_header("vary", "accept-encoding")

    cond do
      etag in get_req_header(conn, "if-none-match") ->
        send_resp(conn, 304, "")

      gzip_accepted?(conn) ->
        conn
        |> put_resp_header("content-encoding", "gzip")
        |> send_resp(200, gzipped)

      true ->
        send_resp(conn, 200, body)
    end
  end

  defp gzip_accepted?(conn) do
    conn
    |> get_req_header("accept-encoding")
    |> Enum.any?(&String.contains?(&1, "gzip"))
  end
end
