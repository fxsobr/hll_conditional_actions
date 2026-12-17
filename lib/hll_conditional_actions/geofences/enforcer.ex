defmodule HllConditionalActions.Geofences.Enforcer do
  @moduledoc """
  Decides, from one reading of the players' positions, what each active map
  area does. Pure: no CRCON, no database, no clock of its own, so every
  timing can be tested.

  Each player who breaks an area starts an *episode*, which lasts until they
  have stayed out of it for the area's `reset_after_seconds`. Within an
  episode:

    * `"observe"` only records the entry;
    * `"warn"` warns on entry and again every `cooldown_seconds`;
    * `"punish"` warns on entry (up to `warning_count` warnings spread over
      `grace_seconds`), then kills while the player is still inside, at most
      once every `cooldown_seconds`, and kicks after `kick_after` kills if set.
      With no grace it kills on the first reading inside.

  Leaving the area for a moment does not give the grace back: only the full
  `reset_after_seconds` out of it does. Players with no position (dead, on
  the spawn screen), on a side the area does not cover or exempt are left
  as they are. A command that failed is given back with `failed/4` and tried
  again five seconds later.
  """

  alias HllConditionalActions.Geofence
  alias HllConditionalActions.Geofence.Grid
  alias HllConditionalActions.Geofences.Fence
  alias HllConditionalActions.Rules.Exemptions

  @retry_seconds 5
  # An episode of a player no longer seen is dropped after this long, or the
  # area's own reset time if it is longer.
  @forget_seconds 600

  defstruct episodes: %{}

  @type t :: %__MODULE__{episodes: %{{term(), String.t()} => map()}}

  @typedoc """
  An active area: the fence and its boundary resolved for each side (`nil`
  where it cannot be resolved on the current layer).
  """
  @type area :: %{fence: Fence.t(), resolved: %{allies: term(), axis: term()}}

  @typedoc """
  A player as read from CRCON: `id`, `name`, `team` (`:allies`, `:axis` or
  nil), `position` (`{x, y, z}` or nil), `is_vip` and `flags`.
  """
  @type player :: map()

  @type intent :: %{
          kind: :entered | :warn | :punish | :kick,
          key: {term(), String.t()},
          fence: Fence.t(),
          player: player(),
          cell: String.t() | nil,
          text: String.t() | nil
        }

  @doc "An empty state."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  One reading: returns the new state and what to do, in order.
  `layer` only names the grid cell a player is in.
  """
  @spec step(t(), [area()], [player()], DateTime.t(), Geofence.Layer.t() | nil) ::
          {t(), [intent()]}
  def step(%__MODULE__{} = state, areas, players, now, layer \\ nil) do
    {episodes, intents} =
      for area <- areas, player <- players, reduce: {state.episodes, []} do
        {episodes, intents} -> visit(episodes, intents, area, player, now, layer)
      end

    {%__MODULE__{episodes: forget(episodes, areas, now)}, Enum.reverse(intents)}
  end

  @doc """
  Gives back a command that did not reach the player, so it is tried again
  in five seconds.
  """
  @spec failed(t(), {term(), String.t()}, :warn | :punish | :kick, DateTime.t()) :: t()
  def failed(%__MODULE__{} = state, key, kind, now) do
    case Map.fetch(state.episodes, key) do
      {:ok, episode} ->
        episode = undo(episode, kind) |> Map.put(:retry_at, DateTime.add(now, @retry_seconds))
        %{state | episodes: Map.put(state.episodes, key, episode)}

      :error ->
        state
    end
  end

  @doc "How many players are in a forbidden area right now."
  @spec inside(t()) :: [{term(), String.t()}]
  def inside(%__MODULE__{episodes: episodes}),
    do: for({key, %{inside?: true}} <- episodes, do: key)

  # ── One player against one area ────────────────────────────────────────────

  defp visit(episodes, intents, %{fence: fence} = area, player, now, layer) do
    with team when team in [:allies, :axis] <- player[:team],
         true <- covers?(fence.teams, team),
         {:ok, position} <- position(player[:position]),
         false <- exempt?(fence, player),
         resolved when not is_nil(resolved) <- area.resolved[team] do
      key = {fence.id, player.id}

      case Geofence.evaluate(resolved, position, tolerance_cm: fence.tolerance_cm).state do
        :prohibited ->
          cell = layer && Grid.cell_at(layer, position)
          {episode, new} = violate(episodes[key], fence, player, now, key, cell)
          {Map.put(episodes, key, episode), Enum.reverse(new) ++ intents}

        :permitted ->
          {comply(episodes, key, fence, now), intents}

        :unavailable ->
          {episodes, intents}
      end
    else
      _skip -> {episodes, intents}
    end
  end

  defp covers?("both", _team), do: true
  defp covers?(teams, team), do: teams == to_string(team)

  # A player on the spawn screen reads as the origin.
  defp position({x, y, _z}) when is_number(x) and is_number(y) and (x != 0 or y != 0),
    do: {:ok, {x, y}}

  defp position(_other), do: :error

  defp exempt?(%Fence{exemptions: exemptions}, player) do
    Exemptions.active?(exemptions) and
      Exemptions.exempt?(exemptions, %{
        player_id: player.id,
        is_vip: player[:is_vip] || false,
        flags: player[:flags] || []
      })
  end

  defp violate(nil, fence, player, now, key, cell) do
    episode = %{
      started_at: now,
      inside?: true,
      compliant_since: nil,
      seen_at: now,
      warnings: 0,
      first_warn_at: nil,
      last_warn_at: nil,
      punishments: 0,
      last_punish_at: nil,
      kicked?: false,
      retry_at: nil
    }

    {episode, actions} = act(episode, fence, player, now, key, cell)
    {episode, [intent(:entered, key, fence, player, cell, nil) | actions]}
  end

  defp violate(episode, fence, player, now, key, cell) do
    %{episode | inside?: true, compliant_since: nil, seen_at: now}
    |> act(fence, player, now, key, cell)
  end

  defp act(episode, %Fence{action: "observe"}, _player, _now, _key, _cell), do: {episode, []}

  defp act(episode, fence, player, now, key, cell) do
    if waiting?(episode, now),
      do: {episode, []},
      else: decide(episode, fence, player, now, key, cell)
  end

  defp decide(episode, %Fence{action: "warn"} = fence, player, now, key, cell) do
    if due?(episode.last_warn_at, fence.cooldown_seconds, now),
      do: warn(episode, fence, player, now, key, cell, fence.cooldown_seconds),
      else: {episode, []}
  end

  defp decide(episode, %Fence{action: "punish"} = fence, player, now, key, cell) do
    grace = fence.grace_seconds

    cond do
      grace > 0 and is_nil(episode.first_warn_at) ->
        warn(episode, fence, player, now, key, cell, grace)

      grace > 0 and seconds(episode.first_warn_at, now) < grace ->
        in_grace(episode, fence, player, now, key, cell)

      true ->
        after_grace(episode, fence, player, now, key, cell)
    end
  end

  # More warnings, spread over the grace.
  defp in_grace(episode, fence, player, now, key, cell) do
    grace = fence.grace_seconds
    spacing = grace / fence.warning_count
    left = grace - round(seconds(episode.first_warn_at, now))

    if episode.warnings < fence.warning_count and due?(episode.last_warn_at, spacing, now),
      do: warn(episode, fence, player, now, key, cell, left),
      else: {episode, []}
  end

  defp after_grace(episode, fence, player, now, key, cell) do
    cond do
      episode.kicked? ->
        {episode, []}

      not due?(episode.last_punish_at, fence.cooldown_seconds, now) ->
        {episode, []}

      is_integer(fence.kick_after) and episode.punishments >= fence.kick_after ->
        {%{episode | kicked?: true}, [intent(:kick, key, fence, player, cell, fence.name)]}

      true ->
        episode = %{episode | punishments: episode.punishments + 1, last_punish_at: now}
        {episode, [intent(:punish, key, fence, player, cell, fence.name)]}
    end
  end

  defp warn(episode, fence, player, now, key, cell, seconds) do
    episode = %{
      episode
      | warnings: episode.warnings + 1,
        first_warn_at: episode.first_warn_at || now,
        last_warn_at: now
    }

    text = Fence.warning(fence, seconds, cell)
    {episode, [intent(:warn, key, fence, player, cell, text)]}
  end

  defp comply(episodes, key, fence, now) do
    case Map.fetch(episodes, key) do
      :error ->
        episodes

      {:ok, %{compliant_since: nil} = episode} ->
        Map.put(episodes, key, %{episode | inside?: false, compliant_since: now, seen_at: now})

      {:ok, episode} ->
        if seconds(episode.compliant_since, now) >= fence.reset_after_seconds,
          do: Map.delete(episodes, key),
          else: Map.put(episodes, key, %{episode | seen_at: now})
    end
  end

  # Episodes of areas no longer active, or of players long gone, end.
  defp forget(episodes, areas, now) do
    fences = Map.new(areas, &{&1.fence.id, &1.fence})

    episodes
    |> Enum.filter(fn {{fence_id, _player}, episode} ->
      case fences[fence_id] do
        nil -> false
        fence -> seconds(episode.seen_at, now) < max(@forget_seconds, fence.reset_after_seconds)
      end
    end)
    |> Map.new()
  end

  defp undo(episode, :warn) do
    warnings = max(episode.warnings - 1, 0)

    %{
      episode
      | warnings: warnings,
        first_warn_at: if(warnings == 0, do: nil, else: episode.first_warn_at),
        last_warn_at: if(warnings == 0, do: nil, else: episode.last_warn_at)
    }
  end

  defp undo(episode, :punish),
    do: %{episode | punishments: max(episode.punishments - 1, 0), last_punish_at: nil}

  defp undo(episode, :kick), do: %{episode | kicked?: false}

  defp waiting?(%{retry_at: %DateTime{} = at}, now), do: DateTime.compare(now, at) == :lt
  defp waiting?(_episode, _now), do: false

  defp due?(nil, _seconds, _now), do: true
  defp due?(at, seconds, now), do: seconds(at, now) >= seconds

  defp seconds(from, to), do: DateTime.diff(to, from, :millisecond) / 1000

  defp intent(kind, key, fence, player, cell, text),
    do: %{kind: kind, key: key, fence: fence, player: player, cell: cell, text: text}
end
