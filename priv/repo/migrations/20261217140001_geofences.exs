defmodule HllConditionalActions.Repo.Migrations.Geofences do
  use Ecto.Migration

  def change do
    # Map areas players must keep out of (or stay in), per server.
    create table(:geofences) do
      add :server_id, references(:servers, on_delete: :delete_all), null: false
      # What rules call it by ("lastcap"), unique on the server.
      add :key, :string, null: false
      add :name, :string, null: false
      add :enabled, :boolean, null: false, default: true
      # "always", or "rules": only while a rule keeps it on.
      add :activation, :string, null: false, default: "rules"
      add :active_until, :utc_datetime
      add :boundary, :map, null: false
      add :teams, :string, null: false, default: "both"
      add :action, :string, null: false, default: "warn"
      add :message, :text
      add :grace_seconds, :integer, null: false, default: 15
      add :warning_count, :integer, null: false, default: 1
      add :cooldown_seconds, :integer, null: false, default: 30
      add :kick_after, :integer
      add :reset_after_seconds, :integer, null: false, default: 120
      add :tolerance_cm, :integer, null: false, default: 200
      add :exemptions, :map

      timestamps(type: :utc_datetime)
    end

    create unique_index(:geofences, [:server_id, :key])

    # Per server: whether the geofences only record what they would do.
    create table(:geofence_settings) do
      add :server_id, references(:servers, on_delete: :delete_all), null: false
      add :dry_run, :boolean, null: false, default: true
      add :poll_seconds, :integer, null: false, default: 2

      timestamps(type: :utc_datetime)
    end

    create unique_index(:geofence_settings, [:server_id])

    # What happened: entries, warnings, kills, kicks, activations.
    create table(:geofence_events) do
      add :server_id, references(:servers, on_delete: :delete_all), null: false
      add :geofence_id, references(:geofences, on_delete: :nilify_all)
      add :geofence_name, :string
      add :kind, :string, null: false
      add :simulated, :boolean, null: false, default: false
      add :player_id, :string
      add :player_name, :string
      add :layer, :string
      add :cell, :string
      add :detail, :text

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create index(:geofence_events, [:server_id, :inserted_at])
  end
end
