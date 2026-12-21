defmodule HllConditionalActions.Balance.StompsTest do
  use ExUnit.Case, async: true

  alias HllConditionalActions.Balance.Stomps

  doctest Stomps

  # 30 a side; `extra` is how much stronger the allies are rated.
  defp match(index, minutes, extra, opts \\ []) do
    warmup =
      for team <- [:allies, :axis], i <- 1..30 do
        rating = if team == :allies, do: 1000 + extra, else: 1000
        %{id: "#{team}-#{i}", team: team, rating: rating, squad: "s#{div(i, 5)}"}
      end

    %{
      id: index,
      map: Keyword.get(opts, :map, "Foy"),
      margin: Keyword.get(opts, :margin, 5),
      minutes: minutes,
      warmup: warmup
    }
  end

  defp fact(report, key), do: Enum.find(report.facts, &(&1.key == key))

  test "a fact that sets the fast stomps apart is clear, one that does not is not" do
    fast = for i <- 1..20, do: match(i, 20, 100 + i)
    slow = for i <- 1..20, do: match(20 + i, 60, i)

    report = Stomps.report(fast ++ slow)

    assert %{matches: 40, fast: 20, swept: 1.0, fast_share: 0.5} = report
    assert %{clear?: true, covered: 40} = gap = fact(report, :rating_gap)
    assert gap.fast > gap.others
    assert %{clear?: false} = fact(report, :players)
  end

  test "what no roster tells is left out, and few matches settle nothing" do
    report = Stomps.report([match(1, 20, 90), match(2, 60, 0)])

    assert fact(report, :rating_gap).clear? == nil
    # No role or level in these rosters.
    for key <- [:officers, :no_leader, :no_commander, :new_players, :level_gap] do
      assert fact(report, key) == nil
    end
  end

  test "a match with no score or no length is not counted" do
    assert %{matches: 1} =
             Stomps.report([
               match(1, 20, 0),
               match(2, nil, 0),
               match(3, 20, 0, margin: nil)
             ])

    assert %{matches: 0, swept: nil, facts: [], maps: []} = Stomps.report([])
  end

  test "a map with many more fast stomps than the others stands out" do
    matches =
      for(i <- 1..20, do: match(i, if(i <= 16, do: 20, else: 60), 0, map: "Mortain")) ++
        for(i <- 21..60, do: match(i, if(i <= 26, do: 20, else: 60), 0, map: "Kursk")) ++
        for(i <- 61..65, do: match(i, 20, 0, map: "Foy"))

    assert [%{map: "Mortain", fast: 0.8, clear?: true}, %{map: "Kursk", clear?: true}] =
             Stomps.report(matches).maps
  end
end
