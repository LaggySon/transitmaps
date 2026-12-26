defmodule Transitmaps.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application
  require Logger

  @gb_refresh_delay :timer.minutes(10)
  @tfl_refresh_delay :timer.minutes(15)
  @tfl_refresh_attempts 6
  @tfl_retry_delay :timer.minutes(10)

  @impl true
  def start(_type, _args) do
    children = [
      TransitmapsWeb.Telemetry,
      Transitmaps.Repo,
      Transitmaps.Gtfs.GeoJsonCache,
      {DNSCluster, query: Application.get_env(:transitmaps, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Transitmaps.PubSub},
      Transitmaps.Catalog,
      Transitmaps.Finder,
      # Live departures: fetches run under their own supervisor, and the
      # caches keep what they fetched.
      {Task.Supervisor, name: Transitmaps.Realtime.tasks()},
      Transitmaps.Realtime,
      Transitmaps.Realtime.Tfl,
      # Start to serve requests, typically the last entry
      TransitmapsWeb.Endpoint,
      # Pre-build the default map responses so the first visit is cached too
      Supervisor.child_spec(
        {Task, &Transitmaps.Gtfs.GeoJsonCache.warm/0},
        id: :geo_json_cache_warm
      ),
      # Railway data refreshes depend on live third-party APIs, so run them
      # after startup instead of making them a deployment gate.
      Supervisor.child_spec(
        {Task, &refresh_gb_rail_on_railway/0},
        id: :railway_gb_rail_refresh
      ),
      Supervisor.child_spec({Task, &refresh_tfl_on_railway/0}, id: :railway_tfl_refresh)
    ]

    # Agency downloads write to the database from a background process, which
    # the test sandbox can't own; tests drive `Agencies.run_import/1` directly.
    children =
      if Application.get_env(:transitmaps, :agency_worker, true),
        do: children ++ [Transitmaps.Agencies.Worker],
        else: children

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Transitmaps.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp refresh_gb_rail_on_railway do
    if System.get_env("RAILWAY_ENVIRONMENT_NAME") do
      # Serve the persisted data and let the GeoJSON cache warm before a
      # large download/import consumes CPU and invalidates that cache.
      Process.sleep(@gb_refresh_delay)
      refresh("Great Britain rail", &Transitmaps.Gtfs.Importer.import_gb_rail/0)
      # The Metro is small; it follows national rail so imports never overlap.
      refresh("Tyne and Wear Metro", &Transitmaps.Gtfs.Importer.import_tyne_wear_metro/0)
    end
  end

  defp refresh_tfl_on_railway do
    if System.get_env("RAILWAY_ENVIRONMENT_NAME") do
      # Stagger this behind the national feed so the two imports never fight
      # each other (or the first visitor) immediately after a deployment.
      Process.sleep(@tfl_refresh_delay)

      # The tracks come from OpenStreetMap's servers, which are often too busy.
      Enum.find(1..@tfl_refresh_attempts, fn attempt ->
        if attempt > 1, do: Process.sleep(@tfl_retry_delay)
        refresh("TfL", fn -> Transitmaps.Gtfs.TflImporter.import(cache: false) end) == :ok
      end)
    end
  end

  defp refresh(label, import) do
    Logger.info("Refreshing #{label} data after Railway startup")

    case import.() do
      {:error, reason} ->
        Logger.error("#{label} startup refresh failed: #{inspect(reason)}")
        :error

      _ok ->
        :ok
    end
  rescue
    error ->
      Logger.error(
        "#{label} startup refresh failed; keeping existing map data:\n" <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      :error
  catch
    kind, reason ->
      Logger.error(
        "#{label} startup refresh failed; keeping existing map data:\n" <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      :error
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    TransitmapsWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
