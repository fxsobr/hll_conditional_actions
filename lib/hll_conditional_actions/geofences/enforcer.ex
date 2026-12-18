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
  `reset_after_seconds` out of it does. A player who *spawns* inside (seen
  without a position, then inside) is handled by the area's `spawn_inside`:
  as anyone else, with the grace started over, or only warned for that life.

  A repeat offender - the `offenses` option gives when each player broke the
  server's areas before - is kicked or banned instead of killed once the
  count reaches the area's `repeat_kick_at` or `repeat_ban_at`.

  Players with no position (dead, on the spawn screen), exempt, on a side or
  in a role the area does not cover are left as they are; being outside
  what the area covers counts as being out of it. A command that failed is
  given back with `failed/4` and tried again five seconds later. When an
  episode ends the player's time inside is handed back as a `:left` intent.
  """

  alias HllConditionalActions.Geofence
  alias HllConditionalActions.Geofence.Grid
  alias HllConditionalActions.Geofences.Fence
  alias HllConditionalActions.Rules.Exemptions

  @retry_seconds 5
  # An episode of a player no longer seen is dropped after this long, or the
  # area's own reset time if it is longer.
  @forget_seconds 600

  defstruct episodes: %{}, placed: %{}

  @type t :: %__MODULE__{episodes: %{{term(), String.t()} => map()}, placed: map()}

  @typedoc """
  An active area: the fence and its boundary resolved for each side (`nil`
  where it cannot be resolved on the current layer).
  """
  @type area :: %{fence: Fence.t(), resolved: %{allies: term(), axis: term()}}

  @typedoc """
  A player as read from CRCON: `id`, `name`, `team` (`:allies`, `:axis` or
  nil), `position` (`{x, y, z}` or nil), `role`, `is_vip` and `flags`.
  """
  @type player :: map()

  @type intent :: %{
          kind: :entered | :warn | :punish | :kick | :ban | :left,
          key: {term(), String.t()},
          fence: Fence.t(),
          player: player(),
          cell: String.t() | nil,
          text: String.t() | nil,
          position: {number(), number()} | nil,
          seconds: non_neg_integer() | nil,
          spawned?: boolean()
        }

  @doc "An empty state."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  One reading: returns the new state and what to do, in order.

  `layer` only names the grid cell a player is in. Options: `:game` (the
  score, for areas that cover only the side ahead) and `:offenses` (player
  id => the moments that player broke the server's areas before).
  """
  @spec step(t(), [area()], [player()], DateTime.t(), Geofence.Layer.t() | nil, keyword()) ::
          {t(), [intent()]}
  def step(%__MODULE__{} = state, areas, players, now, layer \\ nil, opts \\ []) do
    ctx = %{
      now: now,
      layer: layer,
      leading: leading(opts[:game]),
      offenses: Keyword.get(opts, :offenses, %{}),
      placed: state.placed
    }

    {episodes, intents} =
      for area <- areas, player <- players, reduce: {state.episodes, []} do
        {episodes, intents} -> visit(episodes, intents, area, player, ctx)
      end

    {episodes, left} = forget(episodes, areas, now)

    placed = Map.new(players, &{&1.id, position(&1[:position]) != :error})

    {%__MODULE__{episodes: episodes, placed: placed}, Enum.reverse(intents) ++ left}
  end

  @doc """
  Ends every episode (the areas went off, the layer changed): the new state
  and a `:left` intent for each.
  """
  @spec flush(t(), DateTime.t()) :: {t(), [intent()]}
  def flush(%__MODULE__{} = state, now) do
    {_episodes, left} = forget(state.episodes, [], now)
    {new(), left}
  end

  @doc """
  Gives back a command that did not reach the player, so it is tried again
  in five seconds.
  """
  @spec failed(t(), {term(), String.t()}, :warn | :punish | :kick | :ban, DateTime.t()) :: t()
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

  @doc """
  Whether an area covers a player at all: their side (`"leading"` is the
  side ahead, given as `leading`), their role and the exemptions.

      iex> alias HllConditionalActions.Geofences.{Enforcer, Fence}
      iex> fence = %Fence{teams: "leading", roles: ["crewman", "tankcommander"]}
      iex> {Enforcer.covers?(fence, %{id: "a", team: :axis, role: "crewman"}, :axis),
      ...>  Enforcer.covers?(fence, %{id: "a", team: :allies, role: "crewman"}, :axis),
      ...>  Enforcer.covers?(fence, %{id: "a", team: :axis, role: "rifleman"}, :axis),
      ...>  Enforcer.covers?(fence, %{id: "a", team: :axis, role: "crewman"}, nil)}
      {true, false, false, false}
  """
  @spec covers?(Fence.t(), player(), :allies | :axis | nil) :: boolean()
  def covers?(%Fence{} = fence, player, leading) do
    team = player[:team]

    team in [:allies, :axis] and covers_team?(fence.teams, team, leading) and
      covers_role?(fence.roles, player[:role]) and not exempt?(fence, player)
  end

  # ── One player against one area ────────────────────────────────────────────

  defp visit(episodes, intents, %{fence: fence} = area, player, ctx) do
    key = {fence.id, player.id}

    with true <- covers?(fence, player, ctx.leading),
         {:ok, position} <- position(player[:position]),
         resolved when not is_nil(resolved) <- area.resolved[player.team] do
      case Geofence.evaluate(resolved, position, tolerance_cm: fence.tolerance_cm).state do
        :prohibited ->
          cell = ctx.layer && Grid.cell_at(ctx.layer, position)
          spawned? = Map.get(ctx.placed, player.id) == false
          where = %{cell: cell, position: position, spawned?: spawned?}
          {episode, new} = violate(episodes[key], fence, player, ctx, key, where)
          {Map.put(episodes, key, episode), Enum.reverse(new) ++ intents}

        :permitted ->
          {comply(episodes, key, fence, ctx.now), intents}

        :unavailable ->
          {episodes, intents}
      end
    else
      # Dead or on the spawn screen: this life is over.
      :error ->
        {died(episodes, key, ctx.now), intents}

      # Not covered (another side, role, or exempt): as good as out of it.
      false ->
        {comply(episodes, key, fence, ctx.now), intents}

      nil ->
        {episodes, intents}
    end
  end

  # The time inside stops counting, and a warning-only life is over.
  defp died(episodes, key, now) do
    case episodes do
      %{^key => %{inside?: true} = episode} ->
        Map.put(episodes, key, %{
          episode
          | inside?: false,
            inside_seconds: inside_seconds(episode, now),
            inside_since: nil,
            warn_only?: false
        })

      _other ->
        episodes
    end
  end

  defp covers_team?("both", _team, _leading), do: true
  defp covers_team?("leading", team, leading), do: team == leading
  defp covers_team?(teams, team, _leading), do: teams == to_string(team)

  defp covers_role?(roles, _role) when roles in [nil, []], do: true
  defp covers_role?(roles, role) when is_binary(role), do: String.downcase(role) in roles
  defp covers_role?(_roles, _role), do: false

  defp leading(game) do
    case Fence.lead(game) do
      {side, _lead} -> side
      nil -> nil
    end
  end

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

  defp violate(nil, fence, player, ctx, key, where) do
    episode = %{
      fence: fence,
      player: player,
      started_at: ctx.now,
      inside?: true,
      inside_since: ctx.now,
      inside_seconds: 0,
      compliant_since: nil,
      seen_at: ctx.now,
      warnings: 0,
      first_warn_at: nil,
      last_warn_at: nil,
      punishments: 0,
      last_punish_at: nil,
      kicked?: false,
      warn_only?: where.spawned? and fence.spawn_inside == "warn",
      offense: offense(fence, player, ctx),
      retry_at: nil
    }

    {episode, actions} = act(episode, fence, player, ctx.now, key, where)
    {episode, [intent(:entered, key, fence, player, where, nil) | actions]}
  end

  defp violate(episode, fence, player, ctx, key, where) do
    episode
    |> respawned(fence, where.spawned?)
    |> Map.merge(%{
      fence: fence,
      player: player,
      inside?: true,
      inside_since: episode.inside_since || ctx.now,
      compliant_since: nil,
      seen_at: ctx.now
    })
    |> act(fence, player, ctx.now, key, where)
  end

  # Spawning inside again, on an episode still open.
  defp respawned(episode, _fence, false), do: episode

  defp respawned(episode, %Fence{spawn_inside: "grace"}, true),
    do: %{episode | warnings: 0, first_warn_at: nil, last_warn_at: nil, last_punish_at: nil}

  defp respawned(episode, %Fence{spawn_inside: "warn"}, true), do: %{episode | warn_only?: true}
  defp respawned(episode, _fence, true), do: episode

  # Which time this is that the player breaks the server's areas, counting
  # the ones within the area's window.
  defp offense(%Fence{repeat_days: days}, player, ctx) when is_integer(days) do
    since = DateTime.add(ctx.now, -days, :day)
    before = Map.get(ctx.offenses, player.id, [])
    Enum.count(before, &(DateTime.compare(&1, since) == :gt)) + 1
  end

  defp offense(_fence, _player, _ctx), do: 1

  defp act(episode, %Fence{action: "observe"}, _player, _now, _key, _where), do: {episode, []}

  defp act(episode, fence, player, now, key, where) do
    cond do
      waiting?(episode, now) -> {episode, []}
      episode.warn_only? -> decide(episode, %{fence | action: "warn"}, player, now, key, where)
      true -> decide(episode, fence, player, now, key, where)
    end
  end

  defp decide(episode, %Fence{action: "warn"} = fence, player, now, key, where) do
    if due?(episode.last_warn_at, fence.cooldown_seconds, now),
      do: warn(episode, fence, player, now, key, where, fence.cooldown_seconds),
      else: {episode, []}
  end

  defp decide(episode, %Fence{action: "punish"} = fence, player, now, key, where) do
    grace = fence.grace_seconds

    cond do
      grace > 0 and is_nil(episode.first_warn_at) ->
        warn(episode, fence, player, now, key, where, grace)

      grace > 0 and seconds(episode.first_warn_at, now) < grace ->
        in_grace(episode, fence, player, now, key, where)

      true ->
        after_grace(episode, fence, player, now, key, where)
    end
  end

  # More warnings, spread over the grace.
  defp in_grace(episode, fence, player, now, key, where) do
    grace = fence.grace_seconds
    spacing = grace / fence.warning_count
    left = grace - round(seconds(episode.first_warn_at, now))

    if episode.warnings < fence.warning_count and due?(episode.last_warn_at, spacing, now),
      do: warn(episode, fence, player, now, key, where, left),
      else: {episode, []}
  end

  defp after_grace(episode, fence, player, now, key, where) do
    cond do
      episode.kicked? ->
        {episode, []}

      not due?(episode.last_punish_at, fence.cooldown_seconds, now) ->
        {episode, []}

      reached?(fence.repeat_ban_at, episode.offense) ->
        {%{episode | kicked?: true}, [intent(:ban, key, fence, player, where, fence.name)]}

      reached?(fence.repeat_kick_at, episode.offense) ->
        {%{episode | kicked?: true}, [intent(:kick, key, fence, player, where, fence.name)]}

      is_integer(fence.kick_after) and episode.punishments >= fence.kick_after ->
        {%{episode | kicked?: true}, [intent(:kick, key, fence, player, where, fence.name)]}

      true ->
        episode = %{episode | punishments: episode.punishments + 1, last_punish_at: now}
        {episode, [intent(:punish, key, fence, player, where, fence.name)]}
    end
  end

  defp reached?(at, offense), do: is_integer(at) and offense >= at

  defp warn(episode, fence, player, now, key, where, seconds) do
    episode = %{
      episode
      | warnings: episode.warnings + 1,
        first_warn_at: episode.first_warn_at || now,
        last_warn_at: now
    }

    text = Fence.warning(fence, seconds, where.cell)
    {episode, [intent(:warn, key, fence, player, where, text)]}
  end

  defp comply(episodes, key, fence, now) do
    case Map.fetch(episodes, key) do
      :error ->
        episodes

      {:ok, %{compliant_since: nil} = episode} ->
        Map.put(episodes, key, %{
          episode
          | inside?: false,
            inside_seconds: inside_seconds(episode, now),
            inside_since: nil,
            warn_only?: false,
            compliant_since: now,
            seen_at: now
        })

      {:ok, episode} ->
        if seconds(episode.compliant_since, now) >= fence.reset_after_seconds,
          do: Map.put(episodes, key, Map.put(episode, :ended?, true)),
          else: Map.put(episodes, key, %{episode | seen_at: now})
    end
  end

  # Episodes that ended, of areas no longer active, or of players long gone
  # are dropped, each with a `:left` intent.
  defp forget(episodes, areas, now) do
    fences = Map.new(areas, &{&1.fence.id, &1.fence})

    {keep, drop} =
      Enum.split_with(episodes, fn {{fence_id, _player}, episode} ->
        case fences[fence_id] do
          nil ->
            false

          fence ->
            not Map.get(episode, :ended?, false) and
              seconds(episode.seen_at, now) < max(@forget_seconds, fence.reset_after_seconds)
        end
      end)

    left =
      for {key, episode} <- drop do
        %{
          intent(:left, key, episode.fence, episode.player, %{}, nil)
          | seconds: round(inside_seconds(episode, now))
        }
      end

    {Map.new(keep), left}
  end

  defp inside_seconds(%{inside_since: %DateTime{} = since} = episode, now),
    do: episode.inside_seconds + seconds(since, now)

  defp inside_seconds(episode, _now), do: episode.inside_seconds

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

  defp undo(episode, kind) when kind in [:kick, :ban], do: %{episode | kicked?: false}

  defp waiting?(%{retry_at: %DateTime{} = at}, now), do: DateTime.compare(now, at) == :lt
  defp waiting?(_episode, _now), do: false

  defp due?(nil, _seconds, _now), do: true
  defp due?(at, seconds, now), do: seconds(at, now) >= seconds

  defp seconds(from, to), do: DateTime.diff(to, from, :millisecond) / 1000

  defp intent(kind, key, fence, player, where, text) do
    %{
      kind: kind,
      key: key,
      fence: fence,
      player: player,
      cell: where[:cell],
      position: where[:position],
      spawned?: where[:spawned?] || false,
      seconds: nil,
      text: text
    }
  end
end
