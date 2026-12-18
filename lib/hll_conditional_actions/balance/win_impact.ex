defmodule HllConditionalActions.Balance.WinImpact do
  @moduledoc """
  Each player's win impact, the idea behind HLLRecords' match balance:
  how much having that player on a side moves its chance to win, learned
  from every kept match at once rather than one match after another like
  the win rating (`Balance.WinRating`). Simulator only.

  A match is a bet on the allies: its log-odds are the map's lean towards
  them plus, for every player, their impact times the share of the match
  they played for the allies minus the share they played for the axis,
  over #{50} (a full side). A player who played the whole match counts
  fully; one who left after ten minutes, a little. Kills, points and the
  final score do not count - only who won.

  The impacts and leans are fitted together (a logistic regression), each
  pulled towards 0 (`:shrink`): a player with few matches stays near
  average until the results say otherwise, and a new player is average.
  Impacts are on the log-odds scale; `points/1` turns them into rating
  points (400 points = ten times the odds).

  `replay/3` puts on each of the simulator's matches what the impacts
  learned from the matches that ended before it said:

    * `:impact_gap` - the players there when the warmup ended, as the
      balance would read them
    * `:impact_end_gap` - everyone who played it, by the share they
      played, as HLLRecords' match balance does. It knows who stayed and
      who left, so it is not something the balance could have known in
      the warmup: it says how uneven the teams that played were.

  Both with the map's lean, in rating points, allies minus axis.
  """

  @side_size 50
  # How hard each impact is pulled towards 0, and each map's lean. Tuned
  # on CAV's matches of Oct-Dec 2026 (`replay/3` against the warmups).
  @shrink 0.02
  @map_shrink 3.0
  @first_sweeps 20
  @sweeps 3
  # Refitted once this many matches have ended since the last fit.
  @refit_every 20
  @max_step 2.0
  @ln10_400 :math.log(10) / 400

  @type sample :: %{map: String.t() | nil, won: 0 | 1, xs: [{String.t(), float()}]}
  @type model :: %{
          impacts: %{String.t() => float()},
          matches: %{String.t() => non_neg_integer()},
          leans: %{optional(String.t() | nil) => float()},
          shrink: number(),
          map_shrink: number()
        }

  @doc "A model with nothing learned."
  @spec new(keyword()) :: model()
  def new(opts \\ []) do
    %{
      impacts: %{},
      matches: %{},
      leans: %{},
      shrink: Keyword.get(opts, :shrink, @shrink),
      map_shrink: Keyword.get(opts, :map_shrink, @map_shrink)
    }
  end

  @doc """
  A finished match timeline (`WinRating.load/1`) as what the fit reads:
  each player's share of the match on the allies minus on the axis.

      iex> alias HllConditionalActions.Balance.WinImpact
      iex> WinImpact.sample(%{map: "foy", winner: :axis, duration: 1000,
      ...>   players: [%{id: "a", stints: [{0, 1000, :allies}]}, %{id: "b", stints: [{0, 250, :axis}, {250, 500, :allies}]}]})
      %{map: "foy", won: 0, xs: [{"a", 1.0}, {"b", 0.0}]}
  """
  @spec sample(map()) :: sample()
  def sample(%{map: map, winner: winner, duration: duration, players: players}) do
    xs =
      for %{id: id, stints: stints} <- players,
          is_binary(id),
          do: {id, Enum.sum_by(stints, &signed_seconds/1) / max(duration, 1)}

    %{map: map, won: if(winner == :allies, do: 1, else: 0), xs: xs}
  end

  defp signed_seconds({from, to, :allies}), do: to - from
  defp signed_seconds({from, to, _axis}), do: from - to

  @doc """
  Fits the model to `samples`, starting from `model` (a warm start when it
  already learned most of them), with `sweeps` passes over every player.
  """
  @spec fit(model(), [sample()], pos_integer()) :: model()
  def fit(model, [], _sweeps), do: model

  def fit(model, samples, sweeps) do
    samples = List.to_tuple(samples)
    count = tuple_size(samples)

    by_player =
      for i <- (count - 1)..0//-1,
          {id, x} <- elem(samples, i).xs,
          x != 0,
          reduce: %{} do
        acc -> Map.update(acc, id, [{i, x}], &[{i, x} | &1])
      end

    by_map =
      Enum.group_by(0..(count - 1)//1, &elem(samples, &1).map, &{&1, @side_size * 1.0})

    won = for i <- 0..(count - 1)//1, into: %{}, do: {i, elem(samples, i).won}

    z =
      for i <- 0..(count - 1)//1, into: %{} do
        s = elem(samples, i)

        {i,
         Map.get(model.leans, s.map, 0.0) +
           Enum.sum_by(s.xs, fn {id, x} -> Map.get(model.impacts, id, 0.0) * x end) /
             @side_size}
      end

    {impacts, leans, _z} =
      Enum.reduce(1..sweeps//1, {model.impacts, model.leans, z}, fn _sweep, {impacts, leans, z} ->
        {impacts, z} = sweep(by_player, impacts, z, won, model.shrink)
        {leans, z} = sweep(by_map, leans, z, won, model.map_shrink)
        {impacts, leans, z}
      end)

    matches = Map.new(by_player, fn {id, entries} -> {id, length(entries)} end)
    %{model | impacts: impacts, leans: leans, matches: matches}
  end

  # One Newton step on each coefficient in turn, the others held.
  defp sweep(columns, coefs, z, won, shrink) do
    Enum.reduce(columns, {coefs, z}, fn {key, entries}, {coefs, z} ->
      beta = Map.get(coefs, key, 0.0)

      {grad, hess} =
        Enum.reduce(entries, {-shrink * beta, shrink}, fn {i, x}, {g, h} ->
          p = logistic(Map.fetch!(z, i))
          w = x / @side_size
          {g + (Map.fetch!(won, i) - p) * w, h + p * (1 - p) * w * w}
        end)

      step = (grad / hess) |> max(-@max_step) |> min(@max_step)

      z =
        Enum.reduce(entries, z, fn {i, x}, z ->
          Map.update!(z, i, &(&1 + step * x / @side_size))
        end)

      {Map.put(coefs, key, beta + step), z}
    end)
  end

  @doc "A player's impact, 0 for one never seen."
  @spec impact(model(), String.t()) :: float()
  def impact(model, id), do: Map.get(model.impacts, id, 0.0)

  @doc """
  Log-odds as rating points.

      iex> HllConditionalActions.Balance.WinImpact.points(:math.log(10))
      400.0
  """
  @spec points(number()) :: float()
  def points(log_odds), do: log_odds / @ln10_400

  @doc """
  How far apart the sides are, in rating points, allies minus axis: the
  map's lean plus each player's impact times `x` (1 for a whole match on
  the allies, -1 on the axis, a share for part of it), over a full side.
  """
  @spec gap(model(), String.t() | nil, [{String.t(), number()}]) :: float()
  def gap(model, map, xs) do
    players = Enum.sum_by(xs, fn {id, x} -> impact(model, id) * x end) / @side_size
    points(Map.get(model.leans, map, 0.0) + players)
  end

  # ── Replaying the stored matches ───────────────────────────────────────────

  @doc """
  Puts `:impact_gap` and `:impact_end_gap` on each of the simulator's
  matches (see the moduledoc), each from the timelines that ended before
  the match was decided. `timelines` are `WinRating.load/1`'s, in the
  order they ended. A match with no time or no roster gets nils.
  """
  @spec replay([map()], [map()], keyword()) :: [map()]
  def replay(matches, timelines, opts \\ []) do
    matches |> replay_with_model(timelines, opts) |> elem(0)
  end

  @doc """
  `replay/3`, and the model fitted on every timeline, for `leaders/3`.
  """
  @spec replay_with_model([map()], [map()], keyword()) :: {[map()], model()}
  def replay_with_model(matches, timelines, opts \\ []) do
    by_key = Map.new(timelines, &{&1.key, &1})

    {timed, untimed} =
      matches
      |> Enum.with_index()
      |> Enum.map(fn {match, index} -> {index, match, decided_at(match)} end)
      |> Enum.split_with(&elem(&1, 2))

    learnable =
      for t <- timelines, t.winner in [:allies, :axis], do: {t.ended_at, sample(t)}

    {done, {model, seen, left, since}} =
      timed
      |> Enum.sort_by(&elem(&1, 2), DateTime)
      |> Enum.map_reduce({new(opts), [], learnable, 0}, fn {index, match, at}, fit ->
        {model, _seen, _left, _since} = fit = learn_until(fit, at)
        {{index, with_gaps(match, model, by_key)}, fit}
      end)

    # Whatever ended after the last match, learned too for the leaders.
    seen = Enum.reverse(Enum.map(left, &elem(&1, 1)), seen)
    sweeps = if model.impacts == %{}, do: @first_sweeps, else: @sweeps
    model = if since + length(left) > 0, do: fit(model, seen, sweeps), else: model

    matches =
      (done ++ Enum.map(untimed, fn {index, match, _at} -> {index, blank(match)} end))
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(&elem(&1, 1))

    {matches, model}
  end

  @doc """
  The `count` players with the highest and the lowest impact among those
  with `min_matches` or more: `%{best: [...], worst: [...]}`, each
  `%{id, name, points, matches}`, `names` giving the names.
  """
  @spec leaders(model(), %{String.t() => String.t()}, keyword()) :: map()
  def leaders(model, names, opts \\ []) do
    count = Keyword.get(opts, :count, 10)
    min_matches = Keyword.get(opts, :min_matches, 10)

    ranked =
      for {id, impact} <- model.impacts,
          matches = Map.get(model.matches, id, 0),
          matches >= min_matches do
        %{id: id, name: Map.get(names, id, id), points: points(impact), matches: matches}
      end
      |> Enum.sort_by(& &1.points, :desc)

    %{
      best: Enum.take(ranked, count),
      worst: ranked |> Enum.reverse() |> Enum.take(count)
    }
  end

  defp decided_at(match), do: Map.get(match, :decided_at) || Map.get(match, :started_at)

  # Takes in the timelines that ended by `at`, refitting once enough are new.
  defp learn_until({model, seen, left, since}, at) do
    {now, later} =
      Enum.split_while(left, fn {ended, _s} -> DateTime.compare(ended, at) != :gt end)

    seen = Enum.reverse(Enum.map(now, &elem(&1, 1)), seen)
    since = since + length(now)

    cond do
      since >= @refit_every and model.impacts == %{} ->
        {fit(model, seen, @first_sweeps), seen, later, 0}

      since >= @refit_every ->
        {fit(model, seen, @sweeps), seen, later, 0}

      true ->
        {model, seen, later, since}
    end
  end

  defp with_gaps(match, model, by_key) do
    warmup = for %{id: id, team: team} <- Map.get(match, :warmup, []), do: {id, sign(team)}

    finished =
      case Map.get(by_key, {match[:server_id], to_string(match[:id])}) do
        nil -> for %{id: id, team: team} <- match.players, do: {id, sign(team)}
        timeline -> sample(timeline).xs
      end

    match
    |> Map.put(:impact_gap, if(two_sides?(warmup), do: gap(model, match.map, warmup)))
    |> Map.put(:impact_end_gap, if(two_sides?(finished), do: gap(model, match.map, finished)))
  end

  defp two_sides?(xs), do: Enum.any?(xs, &(elem(&1, 1) > 0)) and Enum.any?(xs, &(elem(&1, 1) < 0))

  defp blank(match), do: match |> Map.put(:impact_gap, nil) |> Map.put(:impact_end_gap, nil)

  defp sign(:allies), do: 1.0
  defp sign(:axis), do: -1.0
  defp sign(_none), do: 0.0

  defp logistic(x), do: 1 / (1 + :math.exp(-x))
end
