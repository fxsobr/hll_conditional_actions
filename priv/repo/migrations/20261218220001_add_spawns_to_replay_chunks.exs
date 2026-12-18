defmodule HllConditionalActions.Repo.Migrations.AddSpawnsToReplayChunks do
  use Ecto.Migration

  def change do
    alter table(:replay_chunks) do
      add :spawns, :binary
    end
  end
end
