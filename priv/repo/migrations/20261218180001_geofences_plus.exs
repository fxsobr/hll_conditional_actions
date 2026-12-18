defmodule HllConditionalActions.Repo.Migrations.GeofencesPlus do
  use Ecto.Migration

  def change do
    alter table(:geofences) do
      # Only these roles break the area; empty means everyone.
      add :roles, {:array, :string}, null: false, default: []
      # A player who spawns inside: "same", "grace" (the grace starts over)
      # or "warn" (only warned for that life).
      add :spawn_inside, :string, null: false, default: "same"
      # activation "score": on while one side leads by this many points.
      add :min_lead, :integer, null: false, default: 3
      # activation "players": on while the server has fewer players.
      add :max_players, :integer, null: false, default: 40
      # Repeat offenders: offenses counted over these days...
      add :repeat_days, :integer
      # ...the offense that kicks instead of killing, and the one that bans.
      add :repeat_kick_at, :integer
      add :repeat_ban_at, :integer
      add :ban_hours, :integer, null: false, default: 24
    end

    alter table(:geofence_settings) do
      # Kills, kicks and bans are posted to this Discord webhook.
      add :webhook_id, references(:discord_webhooks, on_delete: :nilify_all)
      add :notify_simulated, :boolean, null: false, default: false
      # Read positions even with no area on, for the live map and trails.
      add :track_always, :boolean, null: false, default: false
    end

    alter table(:geofence_events) do
      # Where the player stood, in game centimetres.
      add :x, :float
      add :y, :float
      # "left": how long the player was inside.
      add :seconds, :integer
    end

    create index(:geofence_events, [:server_id, :player_id, :inserted_at])
  end
end
