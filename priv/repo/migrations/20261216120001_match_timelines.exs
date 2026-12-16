defmodule HllConditionalActions.Repo.Migrations.MatchTimelines do
  use Ecto.Migration

  # CRCON's match history keeps, besides each player's totals, when every
  # player joined, switched sides or squads and left (`units`), and when each
  # sector changed hands (`cap_flips`). Both are kept now, so a player's part
  # in a match can be weighed by the situation they played in: the score when
  # they joined, how long they stayed, who was on the server at the warmup.
  def change do
    alter table(:player_match_stats) do
      # [%{"ts" => seconds since the match started, "team" => 1 | 2 | -111,
      #    "squad" => index, "role" => id}], in time order; -111 is "none".
      add :units, {:array, :map}
    end

    alter table(:player_match_imports) do
      # [%{"ts" => seconds, "allied" => score, "axis" => score}]; null when
      # the match was read before the timelines were kept.
      add :cap_flips, {:array, :map}
    end
  end
end
