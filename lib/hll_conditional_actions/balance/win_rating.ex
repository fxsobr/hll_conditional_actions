defmodule HllConditionalActions.Balance.WinRating do
  @moduledoc """
  A rating for winning, learned from each player's part in each match and
  the situation they played it in - the idea behind HLLRecords' Win ELO, on
  the matches this app keeps. Simulator only: the balance itself still uses
  the season rating.

  Every stretch a player spent on one side (a *stint*, from the unit
  history in `Players.MatchStat.units`) is a small bet on that side: its
  chance to win, from

    * the strength of both sides - each side's average rating, weighed by
      how long each player was on it
    * the score when the stint began (`Players.MatchImport.cap_flips`):
      joining the side that is behind is joining the likely loser
    * the side the map favours, learned from the results as they come
      (with five wins each way to start from)

  When the match ends, the rating moves by how surprising the result was:
  `k` times the share of the match played times (result - chance). Winning
  as the underdog, or after joining the side that was behind, is worth a
  lot; a win the strength and the score already promised, little. Kills
  and points do not count - only winning does.

    * a player who left a side that went on to lose counts at least half a
      match: leaving early does not escape the loss
    * a new player's rating moves up to three times faster, settling as
      their matches add up

  `predict/3` is the test the balance has to pass: the players on the
  server when the warmup ended, with the ratings they had from the matches
  that ended before, plus the map's lean and the difference in players - no
  more than the balance can know when it decides.
  """

  import Ecto.Query

  alias HllConditionalActions.Players.MatchImport
  alias HllConditionalActions.Players.MatchStat
  alias HllConditionalActions.Repo

  @start 1000
  # Tuned on CAV's matches of Oct-Dec 2026: 48 foresaw the warmup better
  # than 16 or 32, and 64 no better.
  @k 48
  # Each point of lead when a stint begins, on the log-odds of winning.
  @score_weight 0.35
  @ln10_400 :math.log(10) / 400
  # The unit history starts when the warmup ends, two minutes in; whoever
  # has a unit by then (with a little slack) was there for the decision.
  @warmup_seconds 120
  @warmup_slack 60
  @min_stint 60
  @min_loss_share 0.5
  @min_seconds 300
  # Points for each player one side has over the other at the warmup.
  @size_points 10

  @type side :: :allies | :axis
  @type stint :: {non_neg_integer(), non_neg_integer(), side()}
  @type state :: %{
          ratings: %{String.t() => {float(), non_neg_integer()}},
          maps: map(),
          k: number(),
          score_weight: number(),
          size_points: number()
        }

  @doc """
  A rating with no match learned yet. `:k` (#{@k}) is how far one match
  moves a settled player, `:score_weight` (#{@score_weight}) how much each
  point of lead adds to the log-odds of winning, `:size_points`
  (#{@size_points}) how many points each extra player at the warmup is
  worth to a side.
  """
  @spec new(keyword()) :: state()
  def new(opts \\ []) do
    %{
      ratings: %{},
      maps: %{},
      k: Keyword.get(opts, :k, @k),
      score_weight: Keyword.get(opts, :score_weight, @score_weight),
      size_points: Keyword.get(opts, :size_points, @size_points)
    }
  end

  @doc "A player's rating and how many matches taught it."
  @spec rating(state(), String.t()) :: {float(), non_neg_integer()}
  def rating(state, id), do: Map.get(state.ratings, id, {@start * 1.0, 0})

  # ── Stints ─────────────────────────────────────────────────────────────────

  @doc """
  The stretches a player spent on one side, from their unit history: from
  each unit to the next (or to the end of the match), a change of squad or
  role on the same side continuing the stretch.

      iex> alias HllConditionalActions.Balance.WinRating
      iex> WinRating.stints([
      ...>   %{"ts" => 121, "team" => 2, "squad" => 0},
      ...>   %{"ts" => 250, "team" => 2, "squad" => 13},
      ...>   %{"ts" => 564, "team" => -111},
      ...>   %{"ts" => 900, "team" => 1}
      ...> ], 1260)
      [{121, 564, :axis}, {900, 1260, :allies}]
  """
  @spec stints([map()] | nil, non_neg_integer()) :: [stint()]
  def stints(nil, _duration), do: []

  def stints(units, duration) do
    units = Enum.sort_by(units, & &1["ts"])
    ends = Enum.map(tl(units ++ [%{"ts" => duration}]), & &1["ts"])

    units
    |> Enum.zip(ends)
    |> Enum.map(fn {unit, to} -> {unit["ts"], min(to, duration), side(unit["team"])} end)
    |> Enum.reject(fn {from, to, side} -> side == nil or to <= from end)
    |> merge()
  end

  defp merge([{from, to, side}, {from2, to2, side} | rest]) when from2 <= to,
    do: merge([{from, max(to, to2), side} | rest])

  defp merge([stint | rest]), do: [stint | merge(rest)]
  defp merge([]), do: []

  defp side(1), do: :allies
  defp side(2), do: :axis
  defp side(_none), do: nil

  @doc """
  The players there when the warmup ended, with the side they were on.

      iex> alias HllConditionalActions.Balance.WinRating
      iex> WinRating.warmup([
      ...>   %{id: "a", stints: [{121, 900, :allies}]},
      ...>   %{id: "b", stints: [{400, 900, :axis}]}
      ...> ])
      [%{id: "a", team: :allies}]
  """
  @spec warmup([map()]) :: [map()]
  def warmup(players) do
    for %{id: id, stints: [{from, _to, side} | _rest]} <- players,
        from <= @warmup_seconds + @warmup_slack,
        do: %{id: id, team: side}
  end

  # ── Learning ───────────────────────────────────────────────────────────────

  @doc """
  Learns from one finished match: `%{map:, duration:, winner:, flips:,
  players: [%{id:, stints:}]}`, `flips` being `{seconds, allied, axis}` in
  time order. A match with no winner, or too short, teaches nothing.
  """
  @spec learn(state(), map()) :: state()
  def learn(state, %{winner: winner, duration: duration} = match)
      when winner in [:allies, :axis] and is_integer(duration) and duration >= @min_seconds do
    strength = %{
      allies: side_rating(state, match, :allies),
      axis: side_rating(state, match, :axis)
    }

    lean = map_lean(state, match.map)

    ratings =
      Enum.reduce(match.players, state.ratings, fn player, ratings ->
        learn_player(ratings, state, player, match, strength, lean)
      end)

    %{state | ratings: ratings, maps: count_map(state.maps, match.map, winner)}
  end

  def learn(state, _match), do: state

  defp learn_player(ratings, state, %{id: id, stints: stints}, match, strength, lean) do
    counted = Enum.filter(stints, fn {from, to, _side} -> to - from >= @min_stint end)

    if counted == [] do
      ratings
    else
      {rating, matches} = rating(state, id)
      k = state.k * (1 + 2 * 5 / (5 + matches))
      last = List.last(stints)

      delta =
        Enum.sum_by(counted, fn stint ->
          k * stint_surprise(stint, stint == last, state, match, strength, lean)
        end)

      Map.put(ratings, id, {rating + delta, matches + 1})
    end
  end

  # The share of the match a stint played times (result - chance).
  defp stint_surprise({from, to, side}, last?, state, match, strength, lean) do
    lead = lead(match.flips, from, side)
    chance = chance(strength, lean, side, lead * state.score_weight)
    won = if side == match.winner, do: 1, else: 0
    share = (to - from) / match.duration
    left_a_loss? = won == 0 and last? and to < match.duration - @min_stint
    share = if left_a_loss?, do: max(share, @min_loss_share), else: share
    share * (won - chance)
  end

  # A side's average rating, each player weighed by their time on it.
  defp side_rating(state, match, side) do
    {sum, weight} =
      for %{id: id, stints: stints} <- match.players,
          {from, to, ^side} <- stints,
          reduce: {0.0, 0} do
        {sum, weight} -> {sum + elem(rating(state, id), 0) * (to - from), weight + (to - from)}
      end

    if weight > 0, do: sum / weight, else: @start * 1.0
  end

  @doc """
  The chance `side` wins, from both sides' strength, the map's lean towards
  the allies and `side`'s lead in sectors, both already as log-odds.

      iex> alias HllConditionalActions.Balance.WinRating
      iex> WinRating.chance(%{allies: 1000, axis: 1000}, 0.0, :allies, 0)
      0.5
      iex> WinRating.chance(%{allies: 1000, axis: 1000}, 0.0, :axis, 1) > 0.5
      true
  """
  @spec chance(map(), float(), side(), number()) :: float()
  def chance(strength, lean, side, lead) do
    other = other(side)
    map = if side == :allies, do: lean, else: -lean
    logistic(@ln10_400 * (strength[side] - strength[other]) + map + lead)
  end

  # `side`'s lead in sectors when a stint begins at `at`.
  defp lead(flips, at, side) do
    case flips |> Enum.take_while(fn {ts, _allied, _axis} -> ts <= at end) |> List.last() do
      {_ts, allied, axis} -> if side == :allies, do: allied - axis, else: axis - allied
      nil -> 0
    end
  end

  # The map's lean towards the allies, as log-odds of their win rate there,
  # starting from five wins each way.
  defp map_lean(state, map) do
    {allies, total} = Map.get(state.maps, map, {0, 0})
    p = (allies + 5) / (total + 10)
    :math.log(p / (1 - p))
  end

  defp count_map(maps, map, winner) do
    allies = if winner == :allies, do: 1, else: 0
    Map.update(maps, map, {allies, 1}, fn {a, t} -> {a + allies, t + 1} end)
  end

  # ── Predicting ─────────────────────────────────────────────────────────────

  @doc """
  How far apart the sides are at the warmup, allies minus axis, on the
  rating's scale: `:players` from the players' ratings and how many each
  side has, `:map` the map's lean turned into the same points, and `:gap`
  both together.
  """
  @spec predict(state(), String.t() | nil, [map()]) :: %{
          gap: float() | nil,
          players: float() | nil,
          map: float()
        }
  def predict(state, map, roster) do
    mean = fn side ->
      ratings = for %{id: id, team: ^side} <- roster, do: elem(rating(state, id), 0)
      if ratings != [], do: Enum.sum(ratings) / length(ratings)
    end

    map_points = map_lean(state, map) / @ln10_400
    count = fn side -> Enum.count(roster, &(&1.team == side)) end
    size = (count.(:allies) - count.(:axis)) * state.size_points

    case {mean.(:allies), mean.(:axis)} do
      {a, x} when is_number(a) and is_number(x) ->
        %{gap: a - x + map_points + size, players: a - x + size, map: map_points}

      _one_side ->
        %{gap: nil, players: nil, map: map_points}
    end
  end

  # ── Replaying the stored matches ───────────────────────────────────────────

  @doc """
  Puts on each of the simulator's matches what the win rating knew when it
  was decided: `:win_gap`, `:map_gap` and, for a match read from the
  history, the `:warmup` roster (with the season ratings the match's
  players had). Each is learned from every kept match of `server_ids` that
  ended before - never from itself or anything later.

  A match is decided at `:decided_at` (a recorded plan) or `:started_at`;
  without a timeline or a time it gets nils and the measures skip it.
  """
  @spec attach([map()], [term()], keyword()) :: [map()]
  def attach(matches, server_ids, opts \\ [])
  def attach([], _server_ids, _opts), do: []

  def attach(matches, server_ids, opts) do
    timelines = load(server_ids)
    replay(matches, timelines, opts)
  end

  @doc """
  `attach/3` on timelines already loaded (`load/1`), each `%{key:,
  ended_at:}` plus what `learn/2` reads, in the order they ended.
  """
  @spec replay([map()], [map()], keyword()) :: [map()]
  def replay(matches, timelines, opts \\ []) do
    by_key = Map.new(timelines, &{&1.key, &1})

    targets =
      matches
      |> Enum.with_index()
      |> Enum.map(fn {match, index} -> {index, match, decided_at(match)} end)

    {timed, untimed} = Enum.split_with(targets, &elem(&1, 2))
    timed = Enum.sort_by(timed, &elem(&1, 2), DateTime)

    {done, _state, _left} =
      Enum.reduce(timed, {[], new(opts), timelines}, fn {index, match, at}, {done, state, left} ->
        {state, left} = learn_until(state, left, at)
        {[{index, with_prediction(match, state, by_key)} | done], state, left}
      end)

    (done ++ Enum.map(untimed, fn {index, match, _at} -> {index, blank(match)} end))
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp decided_at(match), do: Map.get(match, :decided_at) || Map.get(match, :started_at)

  defp learn_until(state, [%{ended_at: ended} = timeline | rest] = left, at) do
    if DateTime.compare(ended, at) == :gt,
      do: {state, left},
      else: learn_until(learn(state, timeline), rest, at)
  end

  defp learn_until(state, [], _at), do: {state, []}

  defp with_prediction(match, state, by_key) do
    roster = match_warmup(match, by_key)

    if roster == [] do
      blank(match)
    else
      prediction = predict(state, match.map, roster)

      match
      |> Map.put(:warmup, roster)
      |> Map.put(:win_gap, prediction.gap)
      |> Map.put(:map_gap, prediction.map)
    end
  end

  defp blank(match),
    do: match |> Map.put_new(:warmup, []) |> Map.put(:win_gap, nil) |> Map.put(:map_gap, nil)

  # A recorded plan brings its own warmup roster; a match from the history
  # takes it from its timeline, with the season ratings of its players.
  defp match_warmup(%{warmup: [_ | _] = roster}, _by_key), do: roster

  defp match_warmup(match, by_key) do
    case Map.get(by_key, {match[:server_id], to_string(match[:id])}) do
      nil ->
        []

      timeline ->
        season = Map.new(match.players, &{&1.id, &1.rating})

        for %{id: id} = entry <- warmup(timeline.players),
            do: Map.put(entry, :rating, Map.get(season, id))
    end
  end

  @doc "Every kept match timeline of `server_ids`, in the order they ended."
  @spec load([term()]) :: [map()]
  def load(server_ids) do
    imports =
      MatchImport
      |> where([i], i.server_id in ^server_ids and not is_nil(i.cap_flips))
      |> where([i], not is_nil(i.allied_score) and i.allied_score != i.axis_score)
      |> select([i], {{i.server_id, i.match_id}, {i.allied_score, i.axis_score, i.cap_flips}})
      |> Repo.all()
      |> Map.new()

    MatchStat
    |> where([s], s.server_id in ^server_ids and not is_nil(s.units))
    |> where([s], is_nil(s.mode) or s.mode == "warfare")
    |> select([s], %{
      server_id: s.server_id,
      match_id: s.match_id,
      id: s.player_id,
      map: s.map,
      started_at: s.started_at,
      ended_at: s.ended_at,
      units: s.units
    })
    |> Repo.all()
    |> Enum.group_by(&{&1.server_id, &1.match_id})
    |> Enum.flat_map(fn {key, rows} -> timeline(key, rows, imports[key]) end)
    |> Enum.sort_by(& &1.ended_at, DateTime)
  end

  defp timeline(_key, _rows, nil), do: []

  defp timeline(key, [first | _] = rows, {allied, axis, flips}) do
    with %DateTime{} = started <- first.started_at,
         %DateTime{} = ended <- first.ended_at do
      duration = DateTime.diff(ended, started)

      [
        %{
          key: key,
          map: first.map,
          ended_at: ended,
          duration: duration,
          winner: if(allied > axis, do: :allies, else: :axis),
          flips: for(f <- flips, do: {f["ts"], f["allied"], f["axis"]}),
          players: for(r <- rows, do: %{id: r.id, stints: stints(r.units, duration)})
        }
      ]
    else
      _no_time -> []
    end
  end

  defp other(:allies), do: :axis
  defp other(:axis), do: :allies

  defp logistic(x), do: 1 / (1 + :math.exp(-x))
end
