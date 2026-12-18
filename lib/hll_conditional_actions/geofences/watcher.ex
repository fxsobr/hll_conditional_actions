defmodule HllConditionalActions.Geofences.Watcher do
  @moduledoc """
  Enforces a server's map areas: every `poll_seconds` it reads the current
  layer and the players' positions from CRCON, asks
  `HllConditionalActions.Geofences.Enforcer` what to do and does it - or,
  with `dry_run` on, only records it.

  While no area is on it reads no positions; areas that follow the score or
  the player count only cost a game state read every 15 seconds, the layer
  read anyway. With `track_always` the positions are read even then, every
  five seconds at most, for the live map and the trails. `record_replay`
  reads them the same way and keeps a frame every ten seconds, written to
  the database a minute at a time (`Geofences.save_replay/3`).

  Besides enforcing, it keeps:

    * the last reading of every player (`reading/1`), for the live map
    * each player's trail over the last few minutes (`trail/2`)
    * where each side has spawned over the last minutes, made garrisons,
      outposts and HQs (`spawns/1`, `Geofences.Spawns`), kept with the
      replay too
    * when each player broke the areas before, for repeat offenders

  and raises the rules' `:geofence_entered` trigger when a player enters an
  area that is on. Nothing here may take the server's other processes down:
  a reading that fails or raises is logged in the status and tried again.
  """

  use GenServer

  require Logger

  alias HllConditionalActions.Crcon
  alias HllConditionalActions.Engine.Runner
  alias HllConditionalActions.Geofence
  alias HllConditionalActions.Geofence.Maps
  alias HllConditionalActions.Geofences
  alias HllConditionalActions.Geofences.Enforcer
  alias HllConditionalActions.Geofences.Fence
  alias HllConditionalActions.Geofences.Live
  alias HllConditionalActions.Geofences.Notify
  alias HllConditionalActions.Geofences.Spawns
  alias HllConditionalActions.Servers.Server

  @registry HllConditionalActions.Runtime.Registry
  @idle_ms 5_000
  @error_ms 5_000
  @track_ms 5_000
  @game_seconds 15
  @trail_seconds 300
  @offenses_seconds 600
  @frame_seconds 10
  @frames_per_chunk 6

  def start_link(opts) do
    server = Keyword.fetch!(opts, :server)
    GenServer.start_link(__MODULE__, opts, name: via(server.id))
  end

  def child_spec(opts) do
    server = Keyword.fetch!(opts, :server)
    %{id: {__MODULE__, server.id}, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc false
  def via(server_id), do: {:via, Registry, {@registry, {:geofence, server_id}}}

  @doc """
  Runs one reading now and returns the status (for tests; `:now` overrides
  the clock).
  """
  def run_once(server_id, now \\ nil), do: GenServer.call(via(server_id), {:run_once, now})

  @doc """
  The last reading: `%{at, game, players}`, or nil when the watcher is not
  running or has read no positions yet.
  """
  @spec reading(term()) :: map() | nil
  def reading(server_id), do: ask(server_id, :reading)

  @doc """
  Where a player has been over the last minutes: `%{layer, points}` with
  `points` as `{unix_seconds, x, y}`, oldest first; nil when unknown.
  """
  @spec trail(term(), String.t()) :: map() | nil
  def trail(server_id, player_id), do: ask(server_id, {:trail, player_id})

  @doc """
  The spawn points read from where the players spawned (`Geofences.Spawns`):
  `%{layer, points}`; nil when the watcher is not running.
  """
  @spec spawns(term()) :: map() | nil
  def spawns(server_id), do: ask(server_id, :spawns)

  defp ask(server_id, message) do
    GenServer.call(via(server_id), message, 2_000)
  catch
    :exit, _reason -> nil
  end

  # ── GenServer ──────────────────────────────────────────────────────────────

  @impl GenServer
  def init(opts) do
    %Server{} = server = Keyword.fetch!(opts, :server)
    Geofences.subscribe(server.id)

    state =
      %{
        server: server,
        fences: [],
        settings: nil,
        layer: nil,
        layer_id: nil,
        game: nil,
        game_read_at: nil,
        resolved: %{},
        enforcer: Enforcer.new(),
        offenses: %{},
        offenses_read_at: nil,
        trails: %{},
        seen: Spawns.new(),
        spawns: [],
        frames: [],
        frame_spawns: [],
        reading: nil,
        status: %{state: :starting, at: nil}
      }
      |> load()

    unless Keyword.get(opts, :manual, false), do: schedule(1_000)
    {:ok, state}
  end

  @impl GenServer
  def handle_info(:tick, state) do
    state = safe_run(state, DateTime.utc_now())
    schedule(next_ms(state))
    {:noreply, state}
  end

  def handle_info({:geofences_changed, _server_id}, state),
    do: {:noreply, %{load(state) | offenses_read_at: nil}}

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:status, _from, state), do: {:reply, state.status, state}
  def handle_call(:reading, _from, state), do: {:reply, state.reading, state}

  def handle_call(:spawns, _from, state) do
    unix = DateTime.to_unix(DateTime.utc_now())
    points = Spawns.points(state.spawns, state.layer, unix)
    {:reply, %{layer: state.layer_id, points: points}, state}
  end

  def handle_call({:trail, player_id}, _from, state) do
    reply =
      case state.trails do
        %{^player_id => points} -> %{layer: state.layer_id, points: Enum.reverse(points)}
        _none -> nil
      end

    {:reply, reply, state}
  end

  def handle_call({:run_once, now}, _from, state) do
    state = safe_run(state, now || DateTime.utc_now())
    {:reply, state.status, state}
  end

  defp schedule(ms), do: Process.send_after(self(), :tick, ms)

  defp next_ms(%{status: %{state: :watching}, settings: settings}),
    do: settings.poll_seconds * 1000

  defp next_ms(%{status: %{state: :tracking}, settings: settings}),
    do: max(settings.poll_seconds * 1000, @track_ms)

  defp next_ms(%{status: %{state: :error}}), do: @error_ms
  defp next_ms(_state), do: @idle_ms

  defp load(state) do
    %{
      state
      | fences: Geofences.list_fences(state.server.id),
        settings: Geofences.get_settings(state.server.id),
        resolved: %{}
    }
  end

  # ── One reading ────────────────────────────────────────────────────────────

  defp safe_run(state, now) do
    run(state, now)
  rescue
    exception ->
      Logger.error("[geofence] #{state.server.name}: #{Exception.message(exception)}")
      put_status(state, %{state: :error, error: Exception.message(exception), at: now})
  end

  defp run(state, now) do
    candidates = Enum.filter(state.fences, &(&1.enabled and Fence.boundary(&1) != nil))
    track? = state.settings.track_always or state.settings.record_replay

    # With no area, or only areas a rule has not turned on: nothing to read.
    nothing? = candidates == [] or Enum.all?(candidates, &quiet?(&1, now))

    if nothing? and not track? do
      state |> flush(now) |> save_frames() |> put_status(%{state: :idle, at: now, active: 0})
    else
      case read_game(state, now) do
        {:ok, state} -> read_and_enforce(state, candidates, track?, now)
        {:error, reason} -> put_status(state, %{state: :error, error: reason, at: now})
      end
    end
  end

  defp quiet?(fence, now), do: not Fence.conditional?(fence) and not Fence.active?(fence, now)

  defp read_and_enforce(state, candidates, track?, now) do
    active = Enum.filter(candidates, &Fence.active?(&1, now, state.game))

    if active == [] and not track? do
      state
      |> flush(now)
      |> Map.put(:reading, nil)
      |> put_status(%{state: :idle, at: now, active: 0, game: state.game})
    else
      case Live.players(state.server) do
        {:ok, players} -> act_on(state, active, players, now)
        {:error, reason} -> put_status(state, %{state: :error, error: reason, at: now})
      end
    end
  end

  defp act_on(state, active, players, now) do
    state =
      state |> remember(players, now) |> add_frame(players, now) |> load_offenses(active, now)

    if active == [],
      do: state |> flush(now) |> tracking(players, now),
      else: enforce(state, active, players, now)
  end

  defp read_game(%{game_read_at: at} = state, now) when not is_nil(at) do
    if DateTime.diff(now, at) < @game_seconds, do: {:ok, state}, else: fetch_game(state, now)
  end

  defp read_game(state, now), do: fetch_game(state, now)

  defp fetch_game(state, now) do
    case Live.game(state.server) do
      {:ok, game} ->
        state =
          if game.layer == state.layer_id,
            do: state,
            else: %{
              (state
               |> flush(now)
               |> save_frames())
              | layer_id: game.layer,
                layer: Maps.layer(state.server.game, game.layer),
                resolved: %{},
                trails: %{},
                seen: Spawns.new(),
                spawns: []
            }

        {:ok, %{state | game: game, game_read_at: now}}

      {:error, error} ->
        {:error, error}
    end
  end

  # Every episode ends: the areas went off or the layer changed.
  defp flush(state, now) do
    {enforcer, left} = Enforcer.flush(state.enforcer, now)
    Enum.each(left, &record_left(&1, state))
    %{state | enforcer: enforcer}
  end

  defp tracking(state, players, now) do
    put_status(state, %{
      state: :tracking,
      at: now,
      active: 0,
      layer: state.layer_id,
      known_layer?: state.layer != nil,
      players: Enum.count(players, &Live.placed?/1),
      game: state.game,
      dry_run: state.settings.dry_run
    })
  end

  defp enforce(state, active, players, now) do
    {state, areas} = resolve(state, active)

    {enforcer, intents} =
      Enforcer.step(state.enforcer, areas, players, now, state.layer,
        game: state.game,
        offenses: state.offenses
      )

    {enforcer, state} =
      Enum.reduce(intents, {enforcer, state}, fn intent, {enforcer, state} ->
        carry_out(intent, enforcer, state, now)
      end)

    unavailable =
      for %{fence: f, resolved: r} <- areas, r.allies == nil and r.axis == nil, do: f.name

    %{state | enforcer: enforcer}
    |> put_status(%{
      state: :watching,
      at: now,
      active: length(active),
      active_ids: Enum.map(active, & &1.id),
      layer: state.layer_id,
      known_layer?: state.layer != nil,
      players: Enum.count(players, &Live.placed?/1),
      inside: length(Enforcer.inside(enforcer)),
      unavailable: unavailable,
      game: state.game,
      dry_run: state.settings.dry_run
    })
  end

  # Resolved once per layer and area, for each side.
  defp resolve(state, active) do
    Enum.map_reduce(active, state, fn fence, state ->
      cache_key = {fence.id, fence.updated_at}

      case Map.fetch(state.resolved, cache_key) do
        {:ok, resolved} ->
          {%{fence: fence, resolved: resolved}, state}

        :error ->
          boundary = Fence.boundary(fence)
          resolved = Map.new([:allies, :axis], &{&1, resolved(boundary, state.layer, &1)})

          {%{fence: fence, resolved: resolved},
           %{state | resolved: Map.put(state.resolved, cache_key, resolved)}}
      end
    end)
    |> then(fn {areas, state} -> {state, areas} end)
  end

  defp resolved(boundary, layer, team) do
    case Geofence.resolve(boundary, layer, team) do
      {:ok, resolved} -> resolved
      {:unavailable, _reason} -> nil
    end
  end

  # ── Trails and the last reading ────────────────────────────────────────────

  defp remember(state, players, now) do
    unix = DateTime.to_unix(now)
    since = unix - @trail_seconds

    trails =
      players
      |> Enum.reduce(state.trails, &add_point(&1, &2, unix))
      |> Enum.flat_map(fn {id, points} ->
        kept = Enum.take_while(points, fn {at, _x, _y} -> at > since end)
        if kept == [], do: [], else: [{id, kept}]
      end)
      |> Map.new()

    {seen, spawned} = Spawns.observe(state.seen, players, unix)

    frame_spawns =
      if state.settings.record_replay, do: spawned ++ state.frame_spawns, else: []

    %{
      state
      | trails: trails,
        seen: seen,
        spawns: Spawns.prune(spawned ++ state.spawns, unix),
        frame_spawns: frame_spawns,
        reading: %{at: now, game: state.game, players: players}
    }
  end

  defp add_point(%{position: {x, y, _z}} = player, trails, unix) when x != 0 or y != 0,
    do: Map.update(trails, player.id, [{unix, x, y}], &[{unix, x, y} | &1])

  defp add_point(_unplaced, trails, _unix), do: trails

  # ── Replay ─────────────────────────────────────────────────────────────────

  # A frame every ten seconds while recording, saved a minute at a time.
  defp add_frame(%{settings: %{record_replay: true}, layer_id: layer} = state, players, now)
       when is_binary(layer) do
    unix = DateTime.to_unix(now)

    case state.frames do
      [{last, _players} | _rest] when unix - last < @frame_seconds ->
        state

      frames ->
        placed =
          for player <- players, Live.placed?(player) do
            Map.take(player, [:id, :name, :team, :role, :squad, :position])
          end

        state = %{state | frames: [{unix, placed} | frames]}
        if length(state.frames) >= @frames_per_chunk, do: save_frames(state), else: state
    end
  end

  defp add_frame(state, _players, _now), do: state

  defp save_frames(%{frames: []} = state), do: %{state | frame_spawns: []}

  defp save_frames(state) do
    frames = Enum.reverse(state.frames)
    spawns = Enum.reverse(state.frame_spawns)

    case Geofences.save_replay(state.server.id, state.layer_id, frames, spawns) do
      {:error, changeset} ->
        Logger.error(
          "[geofence] #{state.server.name}: replay not saved: #{inspect(changeset.errors)}"
        )

      _saved ->
        :ok
    end

    %{state | frames: [], frame_spawns: []}
  end

  # ── Repeat offenders ───────────────────────────────────────────────────────

  defp load_offenses(state, active, now) do
    wanted? = Enum.any?(active, &is_integer(&1.repeat_days))

    fresh? =
      state.offenses_read_at && DateTime.diff(now, state.offenses_read_at) < @offenses_seconds

    cond do
      not wanted? ->
        state

      fresh? ->
        state

      true ->
        offenses = Geofences.offenses(state.server.id, state.settings.dry_run, now)
        %{state | offenses: offenses, offenses_read_at: now}
    end
  end

  defp count_offense(state, player_id, now),
    do: %{state | offenses: Map.update(state.offenses, player_id, [now], &[now | &1])}

  # ── Carrying out ───────────────────────────────────────────────────────────

  defp carry_out(%{kind: :entered} = intent, enforcer, state, now) do
    record(intent, "entered", state, if(intent.spawned?, do: "spawned inside"))

    Runner.player_trigger(state.server.id, :geofence_entered,
      player_id: intent.player.id,
      player_name: intent.player.name,
      event: %{
        geofence: intent.fence.key,
        geofence_name: intent.fence.name,
        cell: intent.cell,
        spawned: intent.spawned?
      }
    )

    {enforcer, count_offense(state, intent.player.id, now)}
  end

  defp carry_out(%{kind: :left} = intent, enforcer, state, _now) do
    record_left(intent, state)
    {enforcer, state}
  end

  defp carry_out(%{kind: kind} = intent, enforcer, %{settings: %{dry_run: true}} = state, _now) do
    event = record(intent, past(kind), state, detail(intent))
    Notify.event(state.settings, event)
    {enforcer, state}
  end

  defp carry_out(%{kind: kind, player: player} = intent, enforcer, state, now) do
    case command(kind, state.server, player, intent) do
      {:ok, _result} ->
        event = record(intent, past(kind), state, detail(intent))
        Notify.event(state.settings, event)
        {enforcer, state}

      {:error, error} ->
        record(intent, "failed", state, "#{kind}: #{Exception.message(error)}")
        {Enforcer.failed(enforcer, intent.key, kind, now), state}
    end
  end

  defp command(:warn, server, player, intent),
    do: Crcon.message_player(server, player.id, intent.text)

  defp command(:punish, server, player, intent),
    do: Crcon.punish(server, player.id, intent.text, player_name: player.name)

  defp command(:kick, server, player, intent),
    do: Crcon.kick(server, player.id, intent.text, player_name: player.name)

  defp command(:ban, server, player, intent),
    do:
      Crcon.temp_ban(server, player.id, intent.fence.ban_hours, intent.text,
        player_name: player.name
      )

  defp past(:warn), do: "warned"
  defp past(:punish), do: "punished"
  defp past(:kick), do: "kicked"
  defp past(:ban), do: "banned"

  defp detail(%{kind: :ban} = intent), do: "#{intent.text} (#{intent.fence.ban_hours} h)"
  defp detail(intent), do: intent.text

  defp record_left(intent, state) do
    Geofences.record(intent.fence, "left",
      simulated: state.settings.dry_run,
      player_id: intent.player.id,
      player_name: intent.player.name,
      layer: state.layer_id,
      seconds: intent.seconds
    )
  end

  defp record(intent, kind, state, detail) do
    {x, y} = intent.position || {nil, nil}

    Geofences.record(intent.fence, kind,
      simulated: state.settings.dry_run,
      player_id: intent.player.id,
      player_name: intent.player.name,
      layer: state.layer_id,
      cell: intent.cell,
      detail: detail,
      x: x,
      y: y
    )
  end

  defp put_status(state, status) do
    Geofences.broadcast(state.server.id, {:geofence_status, state.server.id, status})
    %{state | status: status}
  end
end
