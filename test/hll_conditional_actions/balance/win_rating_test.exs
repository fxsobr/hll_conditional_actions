defmodule HllConditionalActions.Balance.WinRatingTest do
  use HllConditionalActions.DataCase, async: true

  import HllConditionalActions.Fixtures

  alias HllConditionalActions.Balance.Analysis
  alias HllConditionalActions.Balance.WinRating
  alias HllConditionalActions.Players.MatchImport
  alias HllConditionalActions.Players.MatchStat

  doctest WinRating

  @t0 ~U[2026-12-01 20:00:00Z]

  # A match of `minutes`, everyone there from the end of the warmup to the
  # end unless a player says otherwise.
  defp timeline(key, ended_minute, winner, players, opts \\ []) do
    duration = Keyword.get(opts, :minutes, 60) * 60

    %{
      key: {1, key},
      map: Keyword.get(opts, :map, "Foy"),
      ended_at: DateTime.add(@t0, ended_minute, :minute),
      duration: duration,
      winner: winner,
      flips: Keyword.get(opts, :flips, [{1, 2, 2}]),
      players:
        for {id, stints} <- players do
          %{
            id: id,
            stints: Enum.map(stints, fn {from, to, side} -> {from, to || duration, side} end)
          }
        end
    }
  end

  defp full(id, side), do: {id, [{120, nil, side}]}

  defp sides(allies, axis),
    do: Enum.map(allies, &full(&1, :allies)) ++ Enum.map(axis, &full(&1, :axis))

  defp learned(timelines), do: Enum.reduce(timelines, WinRating.new(), &WinRating.learn(&2, &1))
  defp rating(state, id), do: state |> WinRating.rating(id) |> elem(0)

  test "winning moves the winners up and the losers down" do
    state = learned([timeline("1", 60, :allies, sides(~w(a1 a2), ~w(x1 x2)))])

    assert rating(state, "a1") > 1000
    assert rating(state, "x1") < 1000
    assert {_rating, 1} = WinRating.rating(state, "a1")
  end

  test "a win as the underdog is worth more than a win as the favourite" do
    # x1 wins once, then a2 wins with x1 on their side: x1's side was the
    # favourite the second time.
    first = learned([timeline("1", 60, :axis, sides(~w(a1), ~w(x1)))])
    favourite = WinRating.learn(first, timeline("2", 120, :axis, sides(~w(a2), ~w(x1 x2))))
    underdog = WinRating.learn(first, timeline("2", 120, :allies, sides(~w(a2), ~w(x1 x2))))

    favourite_gain = rating(favourite, "x2") - 1000
    underdog_gain = rating(underdog, "a2") - 1000
    assert underdog_gain > favourite_gain
  end

  test "joining the side that is behind and winning is worth more than joining at even" do
    flips = [{1, 2, 2}, {600, 1, 4}]

    match =
      timeline(
        "1",
        60,
        :allies,
        [
          {"even", [{120, nil, :allies}]},
          {"behind", [{900, nil, :allies}]},
          full("x1", :axis)
        ],
        flips: flips
      )

    state = learned([match])
    played_even = (3600 - 120) / 3600
    played_behind = (3600 - 900) / 3600

    per_share = fn id, share -> (rating(state, id) - 1000) / share end
    assert per_share.("behind", played_behind) > per_share.("even", played_even)
  end

  test "leaving a match the side goes on to lose still counts half of it" do
    match =
      timeline("1", 60, :axis, [
        {"stayed", [{120, nil, :allies}]},
        {"left", [{120, 600, :allies}]},
        full("x1", :axis)
      ])

    state = learned([match])
    stayed_loss = 1000 - rating(state, "stayed")
    left_loss = 1000 - rating(state, "left")

    # 8 minutes of 60 played, but at least half a match counted.
    assert left_loss >= stayed_loss * 0.5 / ((3600 - 120) / 3600) - 0.001
  end

  test "the map's lean is learned from the results" do
    state =
      for i <- 1..10, reduce: WinRating.new() do
        acc -> WinRating.learn(acc, timeline("#{i}", i * 60, :axis, sides(["a#{i}"], ["x#{i}"])))
      end

    assert %{map: map} = WinRating.predict(state, "Foy", [])
    assert map < 0
    assert %{map: +0.0} = WinRating.predict(state, "Kursk", [])
  end

  test "each extra player at the warmup counts for the side that has it" do
    roster = [
      %{id: "a1", team: :allies},
      %{id: "a2", team: :allies},
      %{id: "x1", team: :axis}
    ]

    assert %{players: +10.0} = WinRating.predict(WinRating.new(), "Kursk", roster)
    assert %{players: +0.0} = WinRating.predict(WinRating.new(size_points: 0), "Kursk", roster)
  end

  test "a short match or one without a winner teaches nothing" do
    short = timeline("1", 60, :allies, sides(~w(a1), ~w(x1)), minutes: 4)
    draw = timeline("2", 60, nil, sides(~w(a1), ~w(x1)))
    assert learned([short, draw]) == WinRating.new()
  end

  test "the replay predicts each match from the matches that ended before it" do
    timelines = [
      timeline("1", 60, :allies, sides(~w(a1 a2), ~w(x1 x2))),
      # The match predicted: a1 and a2 now on the axis.
      timeline("2", 130, :allies, sides(~w(x1 x2), ~w(a1 a2)))
    ]

    match = %{
      server_id: 1,
      id: "2",
      map: "Foy",
      started_at: DateTime.add(@t0, 70, :minute),
      players: Enum.map(~w(a1 a2 x1 x2), &%{id: &1, rating: 1000})
    }

    assert [predicted] = WinRating.replay([match], timelines)
    assert [%{team: :allies} | _rest] = predicted.warmup
    # Match 1 taught that a1 and a2 win; they start match 2 on the axis.
    assert predicted.win_gap < 0

    # Match 2 itself (ended later) taught nothing yet.
    early = %{match | started_at: DateTime.add(@t0, 10, :minute)}
    assert [%{win_gap: gap}] = WinRating.replay([early], timelines)
    assert gap == 0.0
  end

  test "a match with no timeline is left for the measures to skip" do
    match = %{server_id: 1, id: "9", map: "Foy", started_at: @t0, players: []}
    assert [%{win_gap: nil, map_gap: nil, warmup: []}] = WinRating.replay([match], [])
  end

  test "the simulator reads the stored timelines" do
    server = server_fixture()
    now = DateTime.utc_now(:second)

    for {id, minute, winner} <- [{"70", -300, :allies}, {"71", -200, :allies}] do
      ended = DateTime.add(now, minute, :minute)
      started = DateTime.add(ended, -60, :minute)
      {allied, axis} = if winner == :allies, do: {5, 0}, else: {0, 5}

      Repo.insert!(%MatchImport{
        server_id: server.id,
        match_id: id,
        ended_at: ended,
        allied_score: allied,
        axis_score: axis,
        cap_flips: [%{"ts" => 1, "allied" => 2, "axis" => 2}]
      })

      for team <- ["allies", "axis"], i <- 1..32 do
        Repo.insert!(%MatchStat{
          server_id: server.id,
          match_id: id,
          player_id: "#{team}-#{i}",
          team: team,
          mode: "warfare",
          map: "Foy",
          started_at: started,
          ended_at: ended,
          playtime_seconds: 3480,
          units: [%{"ts" => 121, "team" => if(team == "allies", do: 1, else: 2)}],
          inserted_at: now
        })
      end
    end

    result = Analysis.run([server.id], %{"days" => "14"}, :hll)
    win = Enum.find(result.prediction, &(&1.kind == :win))

    assert result.matches == 2
    # The first match has nothing before it to learn from, but is read.
    assert win.covered == 2
    assert win.favourite_won == 1.0
  end
end
