defmodule TransitmapsWeb.LineControllerTest do
  # Turns the application-wide cache on, so it cannot run alongside the
  # async tests that rely on it being off.
  use TransitmapsWeb.ConnCase, async: false

  alias Transitmaps.Gtfs.{GeoJsonCache, GeoJsonStore, Route}
  alias Transitmaps.LineFixture
  alias Transitmaps.Repo

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # Imported with the cache off: an import marks every kept response stale,
    # other tests' among them.
    feed = LineFixture.import!(dir, "api", [{"T1", "FF0000"}], [{"T1", [1, 2, 3]}])

    Application.put_env(:transitmaps, :geojson_cache, true)
    on_exit(fn -> Application.put_env(:transitmaps, :geojson_cache, false) end)

    %{feed: feed, query: query(feed.id, "T1")}
  end

  defp query(feed_id, name) do
    "/api/line?" <>
      URI.encode_query(
        feed: feed_id,
        category: "rail",
        agency: "Tiny Rail",
        name: name,
        color: "#FF0000"
      )
  end

  defp key(feed_id, name), do: {{:line, "Tiny Rail", name, "#FF0000"}, feed_id, ["rail"]}

  test "serves a line's routes and stations, with an ETag", %{conn: conn, query: query} do
    response = get(conn, query)

    assert %{
             "name" => "T1",
             "agency" => "Tiny Rail",
             "category" => "rail",
             "color" => "#FF0000",
             "long_name" => nil,
             "routes" => [%{"from" => "Station 1", "to" => "Station 3", "stops" => [_, _, _]}],
             "stations" => [%{"name" => "Station 1", "id" => _, "lng" => _, "lat" => _}, _, _]
           } = json_response(response, 200)

    assert get_resp_header(response, "cache-control") == ["public, max-age=300"]
    [etag] = get_resp_header(response, "etag")

    assert conn |> put_req_header("if-none-match", etag) |> get(query) |> response(304)

    gzipped = conn |> put_req_header("accept-encoding", "gzip") |> get(query)
    assert get_resp_header(gzipped, "content-encoding") == ["gzip"]
    assert :zlib.gunzip(gzipped.resp_body) == response.resp_body
  end

  test "a line that doesn't exist is not found, and not kept", %{conn: conn, feed: feed} do
    assert %{"error" => "Line T9 not found."} =
             conn |> get(query(feed.id, "T9")) |> json_response(404)

    refute GeoJsonCache.cached?(key(feed.id, "T9"))
    assert GeoJsonStore.get(key(feed.id, "T9")) == nil
  end

  test "a line an import took away is dropped", %{conn: conn, feed: feed, query: query} do
    assert conn |> get(query) |> json_response(200)
    key = key(feed.id, "T1")
    assert GeoJsonCache.cached?(key)

    Repo.delete_all(Route)
    :ok = GeoJsonCache.invalidate(&(&1 == key))
    drain()

    refute GeoJsonCache.cached?(key)
    assert GeoJsonStore.get(key) == nil
    assert conn |> get(query) |> json_response(404)
  end

  # Waits out the rebuild the invalidation started.
  defp drain do
    case :sys.get_state(GeoJsonCache) do
      %{rebuilding: nil, queue: []} -> :ok
      _rebuilding -> drain()
    end
  end

  test "asks for the line", %{conn: conn} do
    for query <- [
          "",
          "?feed=1&category=rail&agency=A&name=T1",
          "?feed=x&category=rail&agency=A&name=T1&color=%23FF0000",
          "?feed=1&category=rail&agency=A&name[]=T1&color=%23FF0000"
        ] do
      assert %{"error" => "Name the line as " <> _} =
               conn |> get("/api/line" <> query) |> json_response(400)
    end
  end
end
