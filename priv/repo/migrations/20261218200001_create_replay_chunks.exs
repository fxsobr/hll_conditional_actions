defmodule HllConditionalActions.Repo.Migrations.CreateReplayChunks do
  use Ecto.Migration

  def change do
    create table(:replay_chunks) do
      add :server_id, references(:servers, on_delete: :delete_all), null: false
      add :layer, :string, null: false
      add :started_at, :utc_datetime, null: false
      add :ended_at, :utc_datetime, null: false
      add :player_ids, {:array, :string}, null: false, default: []
      add :names, {:array, :string}, null: false, default: []
      add :labels, {:array, :string}, null: false, default: []
      add :frames, :binary, null: false

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create index(:replay_chunks, [:server_id, :started_at])

    alter table(:geofence_settings) do
      add :record_replay, :boolean, null: false, default: false
    end
  end
end
