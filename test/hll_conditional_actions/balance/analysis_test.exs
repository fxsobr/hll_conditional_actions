defmodule HllConditionalActions.Balance.AnalysisTest do
  use HllConditionalActions.DataCase, async: true

  import HllConditionalActions.Fixtures

  alias HllConditionalActions.Balance
  alias HllConditionalActions.Balance.Analysis
  alias HllConditionalActions.Balance.Plan
  alias HllConditionalActions.Balance.PlayerRating
  alias HllConditionalActions.Players.MatchImport
  alias HllConditionalActions.Players.MatchStat

  doctest Analysis

  @t0 ~U[2026-11-20 20:00:00Z]

  # 32 a side, in squads of four; `strong` players are rated 1200.
  defp players(strong_allies, strong_axis, opts \\ []) do
    kills = Keyword.get(opts, :kills, {10, 10})

    for team <- [:allies, :axis], i <- 1..32 do
      strong = if team == :allies, do: strong_allies, else: strong_axis
      id = Keyword.get(opts, :ids, %{})[{team, i}] || "#{team}-#{i}"

      %{
        id: id,
        name: id,
        team: team,
        squad: "s#{div(i - 1, 4)}",
        rating: if(i <= strong, do: 1200, else: 1000),
        kills: if(team == :allies, do: elem(kills, 0), else: elem(kills, 1)),
        points: 100
      }
    end
  end

  defp match(id, start_minute, length, winner, players) do
    %{
      server_id: 1,
      id: id,
      map: "Foy",
      mode: "warfare",
      started_at: DateTime.add(@t0, start_minute, :minute),
      ended_at: DateTime.add(@t0, start_minute + length, :minute),
      minutes: length,
      winner: winner,
      players: players,
      # The same teams all along, unless a test says otherwise.
      warmup: players
    }
  end

  test "the gap rule acts on uneven matches and closes the gap" do
    matches = [
      match("1", 0, 25, :allies, players(16, 0)),
      match("2", 30, 80, :axis, players(0, 0))
    ]

    result = Analysis.replay(matches, MapSet.new(), %{"trigger_gap" => "35"})

    assert result.matches == 2
    assert result.fast == 1

    gap = result.rules.gap
    assert gap.fired == 1
    assert gap.fast_share == 1.0
    assert gap.gap_before > 35
    assert gap.gap_after < gap.gap_before
    assert gap.moved > 0
    assert gap.moved_median <= 12
  end

  test "the previous match rule finds a dominant group playing together again" do
    # Match 1: allies win with twice the kills. Match 2 starts five minutes
    # later; the game swapped the factions, so the same group is now axis,
    # and wins again.
    winners = for i <- 1..32, into: %{}, do: {{:axis, i}, "allies-#{i}"}
    losers = for i <- 1..32, into: %{}, do: {{:allies, i}, "axis-#{i}"}

    matches = [
      match("1", 0, 40, :allies, players(0, 0, kills: {20, 10})),
      match("2", 45, 40, :axis, players(0, 0, ids: Map.merge(winners, losers)))
    ]

    result = Analysis.replay(matches, MapSet.new(), %{"stack_bonus" => "40"})
    previous = result.rules.previous

    assert previous.fired == 1
    assert previous.repeat_share == 1.0
    assert previous.repeat_rate == 1.0
    # The bonus made the stack strong: the plan moves some of it.
    assert previous.moved > 0
    # Even teams on rating alone: the gap rule leaves it.
    assert result.rules.gap.fired == 0
    assert result.rules.either.fired == 1
    assert result.rules.both.fired == 0
  end

  test "two dominant wins in a row by the same group make a streak" do
    # The group is "allies-1".."allies-32": allies in match 1, axis in match
    # 2 (the game swapped the factions), allies again in match 3.
    swapped =
      for i <- 1..32, into: %{} do
        {{:axis, i}, "allies-#{i}"}
      end
      |> Map.merge(for i <- 1..32, into: %{}, do: {{:allies, i}, "axis-#{i}"})

    matches = [
      match("1", 0, 40, :allies, players(0, 0, kills: {20, 10})),
      match("2", 45, 40, :axis, players(0, 0, ids: swapped, kills: {10, 20})),
      match("3", 90, 40, :allies, players(0, 0))
    ]

    result = Analysis.replay(matches, MapSet.new(), %{})

    # Matches 2 and 3 follow a dominant win; only 3 follows two in a row.
    assert result.rules.previous.fired == 2
    assert result.rules.streak.fired == 1
    assert result.rules.streak.repeat_share == 0.5
  end

  # Allies: 4 stars at 1600, one in each of 4 squads, and 28 at 914, an
  # average of about 1000. Axis:
  # 32 steady players at 1001. The allies win.
  defp stars do
    allies =
      for i <- 1..32 do
        %{
          id: "a#{i}",
          name: "a#{i}",
          team: :allies,
          squad: "s#{div(i - 1, 4)}",
          rating: if(i in [1, 5, 9, 13], do: 1600, else: 914),
          kills: 10,
          points: 100
        }
      end

    axis =
      for i <- 1..32 do
        %{id: "x#{i}", name: "x#{i}", team: :axis, squad: "s#{div(i - 1, 4)}"}
        |> Map.merge(%{rating: 1001, kills: 10, points: 100})
      end

    allies ++ axis
  end

  test "weighing the stars finds the team the average misses" do
    matches = [match("1", 0, 25, :allies, stars())]

    prediction = Analysis.prediction(matches, 35)
    by = &Enum.find(prediction, fn m -> {m.kind, m.value} == &1 end)

    assert by.({:mean, 0}).favourite_won == 0.0
    assert by.({:top, 15}).favourite_won == 1.0
    assert by.({:weight, 100}).favourite_won == 1.0
    assert by.({:weight, 100}).fast_caught == 1.0

    # On the average the match is even; with the stars weighed, a plan.
    assert Analysis.replay(matches, MapSet.new(), %{}).rules.gap.fired == 0

    weighed = Analysis.replay(matches, MapSet.new(), %{"strong_weight" => "100"}).rules.gap
    assert weighed.fired == 1
    assert weighed.moved > 0
    assert weighed.gap_after < weighed.gap_before
  end

  test "the warmup measures read who was there when the warmup ended" do
    # Even as the teams finished; at the warmup the allies had the stars,
    # and the win rating and the map agree.
    warmup = [
      %{id: "a", team: :allies, rating: 1300},
      %{id: "x", team: :axis, rating: 1000}
    ]

    read =
      match("1", 0, 25, :allies, players(0, 0))
      |> Map.merge(%{warmup: warmup, win_gap: 80.0, map_gap: 20.0})

    unread =
      match("2", 30, 80, :axis, players(0, 0))
      |> Map.merge(%{warmup: [], win_gap: nil, map_gap: 0.4})

    prediction = Analysis.prediction([read, unread], 35)
    by = &Enum.find(prediction, fn m -> m.kind == &1 end)

    assert %{covered: 2} = by.(:mean)
    assert %{covered: 1, favourite_won: 1.0} = by.(:warmup)
    assert %{covered: 1, favourite_won: 1.0} = by.(:win)
    # A lean under a point is no lean.
    assert %{covered: 1} = by.(:map)
    assert %{covered: 1, favourite_won: 1.0} = by.(:warmup_map)
  end

  test "the side the map favours counts in the gap, and the plan evens around it" do
    # Even teams on a map that leans hard to the allies.
    leaning = match("1", 0, 80, :allies, players(4, 4)) |> Map.put(:map_gap, 200.0)

    off = Analysis.replay([leaning], MapSet.new(), %{"trigger_gap" => "35", "map_weight" => "0"})
    assert off.rules.gap.fired == 0

    on = Analysis.replay([leaning], MapSet.new(), %{"trigger_gap" => "35"})
    assert on.params["map_weight"] == 100
    assert %{fired: 1, moved: moved} = on.rules.gap
    assert moved > 0
    assert on.rules.gap.gap_after < on.rules.gap.gap_before
  end

  test "a fast 5-0 is dominant even with fewer kills, when asked" do
    # Match 1: the allies rush the sectors, 5-0 in 15 minutes with fewer
    # kills. The same group is axis in match 2.
    swapped =
      for i <- 1..32, into: %{} do
        {{:axis, i}, "allies-#{i}"}
      end
      |> Map.merge(for i <- 1..32, into: %{}, do: {{:allies, i}, "axis-#{i}"})

    first = match("1", 0, 15, :allies, players(0, 0, kills: {8, 10}))

    matches = [
      Map.put(first, :margin, 5),
      match("2", 20, 40, :axis, players(0, 0, ids: swapped))
    ]

    assert Analysis.replay(matches, MapSet.new(), %{}).rules.previous.fired == 0

    fast = Analysis.replay(matches, MapSet.new(), %{"stomp_minutes" => "30"})
    assert fast.rules.previous.fired == 1
  end

  test "the big gap rule adds the matches far apart to the dominant ones" do
    matches = [
      match("1", 0, 25, :allies, players(16, 0)),
      match("2", 100, 80, :axis, players(4, 0))
    ]

    result = Analysis.replay(matches, MapSet.new(), %{"big_gap" => "60"})

    # 16 strong allies: 100 points apart; 4: 25.
    assert result.rules.big_gap.fired == 1
    assert result.rules.gap.fired == 1
  end

  test "the rules read the warmup's teams, or the ones that finished when asked" do
    # Even in the warmup; the losers' best had left by the end.
    left = match("1", 0, 25, :allies, players(16, 0)) |> Map.put(:warmup, players(4, 4))

    warmup = Analysis.replay([left], MapSet.new(), %{})
    assert warmup.params["teams"] == "warmup"
    assert warmup.rules.gap.fired == 0
    assert %{matches: 1} = Enum.find(warmup.calibration, &(&1.from == 0))

    ended = Analysis.replay([left], MapSet.new(), %{"teams" => "end"})
    assert ended.rules.gap.fired == 1
    assert %{matches: 1} = Enum.find(ended.calibration, &(&1.from == 70))
  end

  test "a match with no warmup teams is not judged, but is the one before the next" do
    swapped =
      for i <- 1..32, into: %{} do
        {{:axis, i}, "allies-#{i}"}
      end
      |> Map.merge(for i <- 1..32, into: %{}, do: {{:allies, i}, "axis-#{i}"})

    unread = match("1", 0, 40, :allies, players(16, 0, kills: {20, 10})) |> Map.put(:warmup, [])

    result =
      Analysis.replay(
        [unread, match("2", 45, 40, :axis, players(0, 0, ids: swapped))],
        MapSet.new(),
        %{}
      )

    assert {result.matches, result.read} == {2, 1}
    assert result.rules.gap.fired == 0
    assert result.rules.previous.fired == 1
  end

  test "a player who must not move stays, whatever the plan" do
    fixed = Enum.map(players(16, 0), &Map.put(&1, :movable?, false))
    matches = [match("1", 0, 25, :allies, fixed)]

    assert %{fired: 1, moved: 0} = Analysis.replay(matches, MapSet.new(), %{}).rules.gap
  end

  test "a recorded plan takes its match's id and final score from CRCON" do
    server = server_fixture()
    ended = DateTime.add(DateTime.utc_now(:second), -1, :day)

    roster =
      for p <- players(4, 0) do
        %{"id" => p.id, "name" => p.name, "team" => to_string(p.team), "rating" => p.rating}
        |> Map.merge(%{
          "squad" => p.squad,
          "role" => "officer",
          "level" => 90,
          "movable" => false
        })
      end

    plan = %Plan{
      server_id: server.id,
      map: "Foy",
      status: "balanced",
      started_at: DateTime.add(ended, -20, :minute),
      ended_at: ended,
      # Read a moment before the last sector counted.
      allied_score: 4,
      axis_score: 1,
      roster: roster,
      end_roster: roster
    }

    Repo.insert!(plan)

    Repo.insert!(%{
      plan
      | started_at: nil,
        ended_at: DateTime.add(ended, 2, :hour),
        status: "measured"
    })

    Repo.insert!(%MatchImport{
      server_id: server.id,
      match_id: "3889",
      ended_at: DateTime.add(ended, -1, :second),
      allied_score: 5,
      axis_score: 0
    })

    assert [seen, end_only] =
             Analysis.live_matches([server.id], 14) |> Enum.sort_by(& &1.ended_at, DateTime)

    assert %{id: "3889", margin: 5, winner: :allies} = seen
    assert [%{role: "officer", level: 90, movable?: false, squad: "s0"} | _] = seen.warmup

    # No record of it: its own score, an id no timeline has, and its only
    # roster is the end's.
    assert %{id: "plan-" <> _, margin: 3, warmup: []} = end_only
  end

  test "calibration counts how often the stronger side won" do
    matches = [
      match("1", 0, 25, :allies, players(16, 0)),
      match("2", 100, 25, :axis, players(16, 0))
    ]

    band = Enum.find(Analysis.calibration(matches), &(&1.from == 70))
    assert band.matches == 2
    assert band.favourite_won == 0.5
    assert band.fast == 1.0
  end

  test "the history comes from the imported matches, with today's ratings" do
    server = server_fixture()
    ended = DateTime.add(DateTime.utc_now(:second), -2, :day)
    started = DateTime.add(ended, -25, :minute)
    now = DateTime.utc_now(:second)

    Repo.insert!(%MatchImport{
      server_id: server.id,
      match_id: "77",
      ended_at: ended,
      allied_score: 5,
      axis_score: 0
    })

    for team <- ["allies", "axis"], i <- 1..32 do
      Repo.insert!(%MatchStat{
        server_id: server.id,
        match_id: "77",
        player_id: "#{team}-#{i}",
        team: team,
        unit_name: "able",
        mode: "warfare",
        map: "Foy",
        started_at: started,
        ended_at: ended,
        playtime_seconds: 1500,
        inserted_at: now
      })
    end

    Repo.insert!(%PlayerRating{game: "hll", player_id: "allies-1", rating: 1500, matches: 20})

    assert [match] = Analysis.history_matches([server.id], 14, :hll)
    assert match.winner == :allies
    assert round(match.minutes) == 25
    assert Enum.find(match.players, &(&1.id == "allies-1")).rating == 1500.0

    result = Analysis.run([server.id], %{"days" => "14"}, :hll)
    assert result.matches == 1
  end

  test "a plan keeps the roster it saw" do
    server = server_fixture()
    Repo.insert!(%PlayerRating{game: "hll", player_id: "a1", rating: 1300, matches: 4})

    players = %{
      "a1" => %{
        "player_id" => "a1",
        "name" => "Ana",
        "team" => "allies",
        "unit_name" => "able",
        "kills" => 12,
        "combat" => 100,
        "offense" => 50
      },
      "x1" => %{"player_id" => "x1", "name" => "Xu", "team" => "axis", "unit_name" => "able"}
    }

    plan = Balance.close_match(server, players, %{"allied_score" => 5, "axis_score" => 0})

    assert %{"rating" => 1120, "matches" => 4, "kills" => 12, "points" => 150} =
             Enum.find(plan.roster, &(&1["id"] == "a1"))

    assert %{"allies" => %{"players" => 1, "kills" => 12}, "axis" => %{"players" => 1}} =
             plan.teams
  end
end
