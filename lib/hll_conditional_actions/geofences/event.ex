defmodule HllConditionalActions.Geofences.Event do
  @moduledoc """
  Something a map area did or saw. `kind` is one of:

    * `"entered"` - a player went into a forbidden area (once per episode)
    * `"warned"`, `"punished"`, `"kicked"`, `"banned"` - what was done, or
      with `simulated` what would have been done
    * `"left"` - the episode ended; `seconds` is how long the player was
      inside
    * `"failed"` - CRCON refused or did not answer
    * `"activated"`, `"deactivated"` - a rule or an admin turned it on or off
  """

  use Ecto.Schema

  @kinds ~w(entered warned punished kicked banned failed left activated deactivated)

  @type t :: %__MODULE__{}

  schema "geofence_events" do
    belongs_to :server, HllConditionalActions.Servers.Server
    belongs_to :geofence, HllConditionalActions.Geofences.Fence
    field :geofence_name, :string
    field :kind, :string
    field :simulated, :boolean, default: false
    field :player_id, :string
    field :player_name, :string
    field :layer, :string
    field :cell, :string
    field :detail, :string
    field :x, :float
    field :y, :float
    field :seconds, :integer

    timestamps(type: :utc_datetime, updated_at: false)
  end

  def kinds, do: @kinds
end
