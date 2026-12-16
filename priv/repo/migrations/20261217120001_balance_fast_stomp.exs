defmodule HllConditionalActions.Repo.Migrations.BalanceFastStomp do
  use Ecto.Migration

  def change do
    alter table(:balance_settings) do
      # A 5-0 over in up to this many minutes makes the previous match
      # dominant whatever the kills and points; 0 turns it off.
      add :stomp_minutes, :integer, null: false, default: 0
      # The simulator's settings saved for this server, so its tab opens on
      # them; null means the simulator's own defaults.
      add :simulator, :map
    end
  end
end
