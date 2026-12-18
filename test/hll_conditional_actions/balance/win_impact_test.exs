defmodule HllConditionalActions.Balance.WinImpactTest do
  use ExUnit.Case, async: true

  alias HllConditionalActions.Balance.WinImpact

  doctest WinImpact

  # Forty matches on one map: "star" always wins, on whichever side; the
  # others are spread evenly.
  defp timelines do
    t0 = ~U[2026-12-01 20:00:00Z]

    for n <- 1..40 do
      side = if rem(n, 2) == 0, do: :allies, else: :axis
      other = if side == :allies, do: :axis, else: :allies

      players =
        [%{id: "star", stints: [{0, 3600, side}]}] ++
          for i <- 1..20 do
            %{
              id: "p#{rem(i + n, 30)}",
              stints: [{0, 3600, if(rem(i, 2) == 0, do: side, else: other)}]
            }
          end

      %{
        key: {1, "m#{n}"},
        map: "foy",
        ended_at: DateTime.add(t0, n * 3600),
        duration: 3600,
        winner: side,
        flips: [],
        players: players
      }
    end
  end

  test "a player who always wins has the highest impact" do
    model = WinImpact.fit(WinImpact.new(), Enum.map(timelines(), &WinImpact.sample/1), 30)

    assert WinImpact.impact(model, "star") > 0
    assert WinImpact.impact(model, "star") > WinImpact.impact(model, "p1")
    assert WinImpact.impact(model, "nobody") == 0.0

    %{best: [best | _], worst: worst} =
      WinImpact.leaders(model, %{"star" => "Star"}, count: 3, min_matches: 10)

    assert best.name == "Star" and best.matches == 40
    assert length(worst) == 3
  end

  test "each match reads only what ended before it" do
    t0 = ~U[2026-12-01 20:00:00Z]

    late = %{
      server_id: 1,
      id: "next",
      map: "foy",
      decided_at: DateTime.add(t0, 50 * 3600),
      warmup: [%{id: "star", team: :axis}, %{id: "p1", team: :allies}],
      players: [%{id: "star", team: :axis}, %{id: "p1", team: :allies}]
    }

    early = %{late | id: "first", decided_at: t0}

    [first, next] = WinImpact.replay([early, late], timelines())

    # Nothing had ended before the first: every player is average.
    assert first.impact_gap == 0.0
    # By the next, the star is known, and on the axis.
    assert next.impact_gap < 0
    assert next.impact_end_gap < 0
  end
end
