defmodule HllConditionalActions.Players.MatchImport do
  @moduledoc """
  A finished match of a server whose player lines were already read into
  `HllConditionalActions.Players.MatchStat`, so it is never read twice.
  """

  use Ecto.Schema

  schema "player_match_imports" do
    belongs_to :server, HllConditionalActions.Servers.Server
    field :match_id, :string
    field :players, :integer, default: 0
    field :ended_at, :utc_datetime
    field :allied_score, :integer
    field :axis_score, :integer
    # When each sector changed hands (`Matches.cap_flips/1`); nil when the
    # match was read before 0.8.
    field :cap_flips, {:array, :map}
    # When the team balance learned from this match.
    field :balance_learned_at, :utc_datetime

    timestamps(type: :utc_datetime, updated_at: false)
  end
end
