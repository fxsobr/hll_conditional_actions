defmodule HllConditionalActions.Geofences.Settings do
  @moduledoc """
  How a server's map areas run. A server without a row uses the defaults.

    * `dry_run` - only record what would happen (warnings, kills, kicks)
      without sending anything to the game; on by default
    * `poll_seconds` - how often players' positions are read
  """

  use Ecto.Schema

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  schema "geofence_settings" do
    belongs_to :server, HllConditionalActions.Servers.Server
    field :dry_run, :boolean, default: true
    field :poll_seconds, :integer, default: 2

    timestamps(type: :utc_datetime)
  end

  @doc "Builds a changeset for the settings form."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(settings, attrs) do
    settings
    |> cast(attrs, [:dry_run, :poll_seconds])
    |> validate_required([:dry_run, :poll_seconds])
    |> validate_number(:poll_seconds, greater_than_or_equal_to: 1, less_than_or_equal_to: 10)
  end
end
