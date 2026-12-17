defmodule HllConditionalActions.Geofences.Watcher do
  @moduledoc """
  Enforces a server's map areas: every `poll_seconds` it reads the current
  layer and the players' positions from CRCON, asks
  `HllConditionalActions.Geofences.Enforcer` what to do and does it - or,
  with `dry_run` on, only records it.

  While no area is active it reads nothing from CRCON. The layer is read
  again every 15 seconds; a new layer starts every episode afresh.
  Nothing here may take the server's other processes down: a reading that
  fails or raises is logged in the status and tried again.
  """

  use GenServer

  require Logger

  alias HllConditionalActions.Crcon
  alias HllConditionalActions.Geofence
  alias HllConditionalActions.Geofence.Maps
  alias HllConditionalActions.Geofences
  alias HllConditionalActions.Geofences.Enforcer
  alias HllConditionalActions.Geofences.Fence
  alias HllConditionalActions.Servers.Server

  @registry HllConditionalActions.Runtime.Registry
  @idle_ms 5_000
  @error_ms 5_000
  @layer_seconds 15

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
        layer_read_at: nil,
        resolved: %{},
        enforcer: Enforcer.new(),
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

  def handle_info({:geofences_changed, _server_id}, state), do: {:noreply, load(state)}
  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:status, _from, state), do: {:reply, state.status, state}

  def handle_call({:run_once, now}, _from, state) do
    state = safe_run(state, now || DateTime.utc_now())
    {:reply, state.status, state}
  end

  defp schedule(ms), do: Process.send_after(self(), :tick, ms)

  defp next_ms(%{status: %{state: :watching}, settings: settings}),
    do: settings.poll_seconds * 1000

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
    active = Enum.filter(state.fences, &(Fence.active?(&1, now) and Fence.boundary(&1) != nil))

    if active == [] do
      %{state | enforcer: Enforcer.new()}
      |> put_status(%{state: :idle, at: now, active: 0})
    else
      with {:ok, state} <- read_layer(state, now),
           {:ok, players} <- read_players(state.server) do
        enforce(state, active, players, now)
      else
        {:error, reason} -> put_status(state, %{state: :error, error: reason, at: now})
      end
    end
  end

  defp read_layer(%{layer_read_at: at} = state, now) when not is_nil(at) do
    if DateTime.diff(now, at) < @layer_seconds, do: {:ok, state}, else: fetch_layer(state, now)
  end

  defp read_layer(state, now), do: fetch_layer(state, now)

  defp fetch_layer(state, now) do
    case Crcon.get_gamestate(state.server) do
      {:ok, gamestate} ->
        layer_id = get_in(gamestate, ["current_map", "id"])

        state =
          if layer_id == state.layer_id,
            do: state,
            else: %{
              state
              | layer_id: layer_id,
                layer: Maps.layer(state.server.game, layer_id),
                resolved: %{},
                enforcer: Enforcer.new()
            }

        {:ok, %{state | layer_read_at: now}}

      {:error, error} ->
        {:error, Exception.message(error)}
    end
  end

  defp read_players(server) do
    case Crcon.get_detailed_players(server) do
      {:ok, %{"players" => players}} when is_map(players) ->
        {:ok, players |> Map.values() |> Enum.map(&player/1)}

      {:ok, _other} ->
        {:ok, []}

      {:error, error} ->
        {:error, Exception.message(error)}
    end
  end

  defp player(raw) do
    %{
      id: raw["player_id"],
      name: raw["name"],
      team: team(raw["team"]),
      position: position(raw["world_position"]),
      is_vip: raw["is_vip"] == true,
      flags: flags(raw["profile"])
    }
  end

  defp team("allies"), do: :allies
  defp team("axis"), do: :axis
  defp team(_other), do: nil

  defp position(%{"x" => x, "y" => y} = p) when is_number(x) and is_number(y),
    do: {x, y, p["z"] || 0}

  defp position(_other), do: nil

  defp flags(%{"flags" => flags}) when is_list(flags) do
    Enum.flat_map(flags, fn
      %{"flag" => flag} -> [flag]
      flag when is_binary(flag) -> [flag]
      _other -> []
    end)
  end

  defp flags(_profile), do: []

  defp enforce(state, active, players, now) do
    {state, areas} = resolve(state, active)
    {enforcer, intents} = Enforcer.step(state.enforcer, areas, players, now, state.layer)
    enforcer = Enum.reduce(intents, enforcer, &carry_out(&1, &2, state, now))

    unavailable =
      for %{fence: f, resolved: r} <- areas, r.allies == nil and r.axis == nil, do: f.name

    %{state | enforcer: enforcer}
    |> put_status(%{
      state: :watching,
      at: now,
      active: length(active),
      layer: state.layer_id,
      known_layer?: state.layer != nil,
      players: Enum.count(players, &placed?/1),
      inside: length(Enforcer.inside(enforcer)),
      unavailable: unavailable,
      dry_run: state.settings.dry_run
    })
  end

  # A player on the spawn screen reads as the origin.
  defp placed?(%{position: {x, y, _z}}), do: x != 0 or y != 0
  defp placed?(_player), do: false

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

  # ── Carrying out ───────────────────────────────────────────────────────────

  defp carry_out(%{kind: :entered} = intent, enforcer, state, _now) do
    record(intent, "entered", state, nil)
    enforcer
  end

  defp carry_out(%{kind: kind} = intent, enforcer, %{settings: %{dry_run: true}} = state, _now) do
    record(intent, past(kind), state, intent.text)
    enforcer
  end

  defp carry_out(%{kind: kind, player: player} = intent, enforcer, state, now) do
    case command(kind, state.server, player, intent.text) do
      {:ok, _result} ->
        record(intent, past(kind), state, intent.text)
        enforcer

      {:error, error} ->
        record(intent, "failed", state, "#{kind}: #{Exception.message(error)}")
        Enforcer.failed(enforcer, intent.key, kind, now)
    end
  end

  defp command(:warn, server, player, text), do: Crcon.message_player(server, player.id, text)

  defp command(:punish, server, player, text),
    do: Crcon.punish(server, player.id, text, player_name: player.name)

  defp command(:kick, server, player, text),
    do: Crcon.kick(server, player.id, text, player_name: player.name)

  defp past(:warn), do: "warned"
  defp past(:punish), do: "punished"
  defp past(:kick), do: "kicked"

  defp record(intent, kind, state, detail) do
    Geofences.record(intent.fence, kind,
      simulated: state.settings.dry_run,
      player_id: intent.player.id,
      player_name: intent.player.name,
      layer: state.layer_id,
      cell: intent.cell,
      detail: detail
    )
  end

  defp put_status(state, status) do
    Geofences.broadcast(state.server.id, {:geofence_status, state.server.id, status})
    %{state | status: status}
  end
end
