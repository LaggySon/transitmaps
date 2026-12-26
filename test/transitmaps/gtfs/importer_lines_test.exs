defmodule Transitmaps.Gtfs.ImporterLinesTest do
  use Transitmaps.DataCase, async: true

  alias Transitmaps.{GtfsFixture, Repo}
  alias Transitmaps.Gtfs.{Feed, Importer, Route, Stop}

  @moduletag :tmp_dir

  defp import_metro!(dir, short_name) do
    zip =
      GtfsFixture.write!(Path.join(dir, "metro.zip"),
        agency: "Tyne and Wear Metro",
        files: [
          {"routes.txt",
           "route_id,agency_id,route_short_name,route_long_name,route_type\n" <>
             "R1,A1,#{short_name},,1\n"}
        ]
      )

    {:ok, feed} = Importer.import_feed("tyne-wear-metro", zip)
    {feed, Repo.get_by!(Route, feed_id: feed.id)}
  end

  test "names the Tyne and Wear Metro's coded lines and gives them their colours",
       %{tmp_dir: dir} do
    {feed, route} = import_metro!(dir, "YEL")

    assert %Feed{label: "Tyne and Wear Metro"} = feed

    assert %Route{
             category: "metro",
             short_name: "Yellow",
             long_name: "Yellow line",
             color: "#FEB300",
             text_color: "#000000"
           } = route
  end

  test "a station keeps the train that shares its name with a replacement bus",
       %{tmp_dir: dir} do
    zip =
      GtfsFixture.write!(Path.join(dir, "rail.zip"),
        files: [
          {"routes.txt",
           "route_id,agency_id,route_short_name,route_long_name,route_type\n" <>
             "BUS,A1,,Carlisle - Whitehaven,714\nTRAIN,A1,,Carlisle - Whitehaven,2\n"},
          {"trips.txt",
           "route_id,service_id,trip_id,direction_id,shape_id\nBUS,S1,T0,0,\nTRAIN,S1,T1,0,SH1\n"},
          {"stop_times.txt",
           "trip_id,arrival_time,departure_time,stop_id,stop_sequence\n" <>
             for(
               trip <- ~w(T0 T1),
               i <- 1..3,
               into: "",
               do: "#{trip},08:0#{i}:00,08:0#{i}:00,ST#{i},#{i}\n"
             )}
        ]
      )

    {:ok, feed} = Importer.import_feed("replacement", zip)

    for stop <- Repo.all(from s in Stop, where: s.feed_id == ^feed.id) do
      assert stop.categories == ["bus", "rail"]
      assert Enum.map(stop.lines, & &1["category"]) == ["bus", "rail"]
    end
  end

  test "leaves a Metro route it doesn't know as the feed has it", %{tmp_dir: dir} do
    {_feed, route} = import_metro!(dir, "SHUTTLE")

    assert %Route{short_name: "SHUTTLE", long_name: nil, color: nil} = route
  end
end
