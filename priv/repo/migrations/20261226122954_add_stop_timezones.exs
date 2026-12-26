defmodule Transitmaps.Repo.Migrations.AddStopTimezones do
  use Ecto.Migration

  # A station's own time zone, where it isn't its feed's: a train's times are
  # shown in each station's local time.
  def up do
    alter table(:stops) do
      add :timezone, :string
    end

    flush()

    # The agencies whose trains cross zones are imported again to learn them:
    # Eurostar, Amtrak, VIA Rail Canada and the Netherlands. The rest pick
    # theirs up with their weekly refresh.
    repo().query!(
      "UPDATE feed_imports SET status = 'queued', updated_at = now() " <>
        "WHERE status = 'ready' " <>
        "AND catalog_id IN ('tdg-82199', 'mdb-11', 'mdb-735', 'mdb-1077')"
    )
  end

  def down do
    alter table(:stops) do
      remove :timezone
    end
  end
end
