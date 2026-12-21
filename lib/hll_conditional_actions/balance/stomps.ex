defmodule HllConditionalActions.Balance.Stomps do
  @moduledoc """
  What the fast stomps have in common: the teams of the warmup compared
  between the matches one side swept in half an hour or less and the others.

  A 5-0 says little by itself. It is how a Warfare match ends whenever a
  side takes every sector before the clock runs out - more than eight in
  ten on CAV's servers. What players feel is a sweep that takes half an
  hour, so that is what is looked at here.

  Only what the balance could read is compared, never what the match became:
  a side that is losing empties and loses its officers *because* it is
  losing. Each fact is a number for the match (`facts/1`), compared with a
  rank test (Mann-Whitney), and called `clear?` only when it stands out more
  than nine facts looked at together would by chance.
  """

  @facts [
    :rating_gap,
    :best_gap,
    :level_gap,
    :head_count_gap,
    :players,
    :officers,
    :no_leader,
    :no_commander,
    :new_players
  ]

  @fast_minutes 30
  @best 5
  @new_level 50
  @leaders ~w(officer tankcommander spotter armycommander artilleryobserver)
  # A two-sided 5% shared among the nine facts.
  @clear_z 2.8
  # Fewer than this on either side says nothing.
  @min_side 10
  @min_map 15

  @type fact :: %{
          key: atom(),
          covered: non_neg_integer(),
          fast: float(),
          others: float(),
          clear?: boolean() | nil
        }

  @doc "The facts compared, in display order."
  @spec facts() :: [atom()]
  def facts, do: @facts

  @doc """
  Compares the fast stomps with the other matches. Each match has its
  `:warmup` roster, `:margin`, `:minutes` and `:map`; one without a score or
  a length is left out.

  Returns how many were read, the share swept 5-0 and swept fast, the facts
  (those no roster could tell are left out) and the maps played
  #{@min_map} times or more.
  """
  @spec report([map()]) :: map()
  def report(matches) do
    matches = Enum.filter(matches, &(is_integer(&1[:margin]) and is_number(&1[:minutes])))
    total = length(matches)

    %{
      matches: total,
      swept: share(matches, &(&1.margin == 5)),
      fast: Enum.count(matches, &fast?/1),
      fast_share: share(matches, &fast?/1),
      facts: compare_facts(matches),
      maps: maps(matches)
    }
  end

  @doc """
  Whether a match was swept 5-0 in half an hour or less.

      iex> alias HllConditionalActions.Balance.Stomps
      iex> Stomps.fast?(%{margin: 5, minutes: 24.5})
      true
      iex> {Stomps.fast?(%{margin: 5, minutes: 50}), Stomps.fast?(%{margin: 3, minutes: 20})}
      {false, false}
  """
  @spec fast?(map()) :: boolean()
  def fast?(%{margin: 5, minutes: minutes}) when is_number(minutes), do: minutes <= @fast_minutes
  def fast?(_match), do: false

  # ── Facts ──────────────────────────────────────────────────────────────────

  @doc """
  What a warmup roster says, one number each; nil for what it does not hold
  (the history has no roles or levels).

      iex> alias HllConditionalActions.Balance.Stomps
      iex> facts = Stomps.facts([
      ...>   %{id: "a", team: :allies, rating: 1100, squad: "able", role: "officer", level: 200},
      ...>   %{id: "x", team: :axis, rating: 1000, squad: "able", role: "armycommander", level: 40}
      ...> ])
      iex> {facts.rating_gap, facts.level_gap, facts.players, facts.no_commander, facts.new_players}
      {100.0, 160.0, 2, 1, 1}
  """
  @spec facts([map()]) :: %{atom() => number() | nil}
  def facts(roster) do
    allies = Enum.filter(roster, &(&1.team == :allies))
    axis = Enum.filter(roster, &(&1.team == :axis))

    if allies == [] or axis == [],
      do: Map.new(@facts, &{&1, nil}),
      else: Map.new(@facts, &{&1, fact(&1, allies, axis)})
  end

  defp fact(:rating_gap, a, x), do: apart(a, x, &mean(values(&1, :rating)))
  defp fact(:best_gap, a, x), do: apart(a, x, &best/1)
  defp fact(:level_gap, a, x), do: apart(a, x, &mean(values(&1, :level)))
  defp fact(:head_count_gap, a, x), do: abs(length(a) - length(x))
  defp fact(:players, a, x), do: length(a) + length(x)

  defp fact(:officers, a, x),
    do: with_roles(a ++ x, fn all -> Enum.count(all, &(&1[:role] == "officer")) end)

  defp fact(:no_leader, a, x),
    do: with_roles(a ++ x, fn _all -> leaderless(a) + leaderless(x) end)

  defp fact(:no_commander, a, x) do
    with_roles(a ++ x, fn _all ->
      Enum.count([a, x], fn side -> not Enum.any?(side, &(&1[:role] == "armycommander")) end)
    end)
  end

  defp fact(:new_players, a, x) do
    case values(a ++ x, :level) do
      [] -> nil
      levels -> Enum.count(levels, &(&1 < @new_level))
    end
  end

  defp apart(a, x, fun) do
    case {fun.(a), fun.(x)} do
      {one, other} when is_number(one) and is_number(other) -> abs(one - other)
      _unknown -> nil
    end
  end

  defp best(side), do: side |> values(:rating) |> Enum.sort(:desc) |> Enum.take(@best) |> mean()

  defp with_roles(players, fun), do: if(values(players, :role) != [], do: fun.(players))

  # Squads of three or more with nobody in a leader's role.
  defp leaderless(side) do
    side
    |> Enum.reject(&is_nil(&1[:squad]))
    |> Enum.group_by(& &1.squad)
    |> Enum.count(fn {_squad, members} ->
      length(members) >= 3 and not Enum.any?(members, &(&1[:role] in @leaders))
    end)
  end

  defp values(players, key), do: for(p <- players, value = p[key], do: value)

  # ── Comparing ──────────────────────────────────────────────────────────────

  defp compare_facts(matches) do
    read = Enum.map(matches, &{facts(Map.get(&1, :warmup) || []), fast?(&1)})

    for key <- @facts,
        pairs = for({facts, fast?} <- read, value = facts[key], do: {value, fast?}),
        {[_ | _] = fast, [_ | _] = others} <- [split(pairs)] do
      %{
        key: key,
        covered: length(pairs),
        fast: mean(fast),
        others: mean(others),
        clear?: if(enough?(fast, others), do: abs(rank_z(fast, others)) >= @clear_z)
      }
    end
  end

  defp split(pairs) do
    {fast, others} = Enum.split_with(pairs, &elem(&1, 1))
    {Enum.map(fast, &elem(&1, 0)), Enum.map(others, &elem(&1, 0))}
  end

  defp enough?(fast, others), do: length(fast) >= @min_side and length(others) >= @min_side

  @doc """
  How far the values of `a` rank above those of `b`, in standard deviations
  of what chance gives (Mann-Whitney, corrected for ties). 0 when every
  value is the same.

      iex> alias HllConditionalActions.Balance.Stomps
      iex> Stomps.rank_z([1, 2, 3], [1, 2, 3])
      0.0
      iex> Stomps.rank_z(Enum.to_list(11..20), Enum.to_list(1..10)) > 3
      true
      iex> Stomps.rank_z([1, 1], [1, 1])
      0.0
  """
  @spec rank_z([number()], [number()]) :: float()
  def rank_z(a, b) do
    {na, nb} = {length(a), length(b)}
    n = na + nb
    in_a = Enum.frequencies(a)

    {rank_sum, ties, _below} =
      (a ++ b)
      |> Enum.frequencies()
      |> Enum.sort()
      |> Enum.reduce({0.0, 0, 0}, fn {value, count}, {sum, ties, below} ->
        rank = below + (count + 1) / 2
        {sum + rank * Map.get(in_a, value, 0), ties + count ** 3 - count, below + count}
      end)

    variance = na * nb / 12 * (n + 1 - ties / max(n * (n - 1), 1))
    above = rank_sum - na * (na + 1) / 2 - na * nb / 2

    if variance > 1.0e-9, do: above / :math.sqrt(variance), else: 0.0
  end

  # ── Maps ───────────────────────────────────────────────────────────────────

  defp maps(matches) do
    total = length(matches)
    fast = Enum.count(matches, &fast?/1)

    for {map, played} <- Enum.group_by(matches, & &1[:map]),
        is_binary(map),
        count = length(played),
        count >= @min_map do
      here = Enum.count(played, &fast?/1)

      %{
        map: map,
        matches: count,
        swept: share(played, &(&1.margin == 5)),
        fast: here / count,
        clear?: clear_share?(here, count, fast - here, total - count)
      }
    end
    |> Enum.sort_by(&{-&1.fast, &1.map})
  end

  # Whether a map's share of fast stomps stands out from the other maps'.
  defp clear_share?(_here, _count, _elsewhere, others) when others < @min_map, do: nil

  defp clear_share?(here, count, elsewhere, others) do
    pooled = (here + elsewhere) / (count + others)
    error = :math.sqrt(pooled * (1 - pooled) * (1 / count + 1 / others))

    error > 0 and abs(here / count - elsewhere / others) / error >= @clear_z
  end

  defp share([], _fun), do: nil
  defp share(list, fun), do: Enum.count(list, fun) / length(list)

  defp mean([]), do: nil
  defp mean(values), do: Enum.sum(values) / length(values)
end
