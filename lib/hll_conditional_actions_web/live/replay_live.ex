defmodule HllConditionalActionsWeb.ReplayLive do
  @moduledoc """
  A recorded match replayed on the map: every player where they stood,
  ten seconds at a time, with play, pause, speed and a bar to jump in
  time - for a report ("he camped the spawn the whole second half") seen
  after the fact.

  Recorded only while the map areas module has `record_replay` on
  (`Geofences.save_replay/3`), and kept a week. With no moment given the
  page lists what can be replayed; `from` and `to` (unix seconds) open a
  stretch, `at` the stretch around a moment, and `player` follows one
  player with their trail of the last two minutes. The map area events of
  the stretch are listed, and marked on the map as they happen.

  The match being played is left out while the players are not to be shown
  (`Geofences.show_players?/0`): it would tell where they are, a minute late.
  """

  use HllConditionalActionsWeb, :live_view

  on_mount {HllConditionalActionsWeb.UserAuth, {:ensure_permission, :view_rules}}

  alias HllConditionalActions.Geofence.Maps
  alias HllConditionalActions.Geofences
  alias HllConditionalActions.Geofences.Spawns
  alias HllConditionalActions.Servers
  alias HllConditionalActionsWeb.GeofenceLive.Text

  import HllConditionalActionsWeb.CommunityComponents, only: [pill_button: 1]
  import HllConditionalActionsWeb.GeofenceLive.MapCanvas, only: [map_canvas: 1]

  @tick_ms 500
  @speeds [5, 10, 30, 60]
  @trail_seconds 120
  @mark_seconds 30

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    user = socket.assigns.current_user

    case Enum.find(Servers.list_servers_for(user), &(to_string(&1.id) == params["server_id"])) do
      nil ->
        {:ok, push_navigate(socket, to: ~p"/")}

      server ->
        {:ok,
         socket
         |> assign(:page_title, gettext("Replay"))
         |> assign(:server, server)
         |> assign_sessions()
         |> assign(:recording?, Geofences.get_settings(server.id).record_replay)
         |> assign(replay: nil, events: [], key: nil, loading?: false, missing?: false)
         |> assign(t: nil, playing?: false, speed: 10, follow: nil, labels?: false, query: "")}
    end
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    socket = assign(socket, :follow, blank(params["player"]))

    case stretch(params, socket.assigns.sessions) do
      nil ->
        {:noreply, assign(socket, replay: nil, key: nil, missing?: params["at"] != nil)}

      {from, to, at} ->
        load(socket, from, to, at)
    end
  end

  # Read again as a stretch opens: a match may have ended, or begun, since.
  defp assign_sessions(socket) do
    sessions = Geofences.replay_sessions(socket.assigns.server.id)

    assign(socket,
      sessions: Geofences.watchable_sessions(sessions),
      hidden_since: Geofences.hidden_since(sessions)
    )
  end

  defp blank(""), do: nil
  defp blank(value), do: value

  # The stretch the parameters ask for: from-to, or the session around `at`.
  defp stretch(%{"from" => from, "to" => to} = params, _sessions) do
    with {from, ""} <- Integer.parse(from),
         {to, ""} <- Integer.parse(to),
         true <- to > from do
      {from, to, unix(params["at"])}
    else
      _bad -> nil
    end
  end

  defp stretch(%{"at" => at}, sessions) do
    with at when is_integer(at) <- unix(at),
         %{} = session <- Enum.find(sessions, &around?(&1, at)) do
      {DateTime.to_unix(session.from), DateTime.to_unix(session.to), at}
    else
      _none -> nil
    end
  end

  defp stretch(_params, _sessions), do: nil

  defp around?(session, at),
    do: DateTime.to_unix(session.from) - 60 <= at and at <= DateTime.to_unix(session.to) + 60

  defp unix(value) when is_binary(value) do
    case Integer.parse(value) do
      {unix, ""} -> unix
      _bad -> nil
    end
  end

  defp unix(_value), do: nil

  defp load(%{assigns: %{key: {from, to}}} = socket, from, to, at) do
    # The same stretch: only the moment, if one was given, moves.
    {:noreply, if(at, do: assign(socket, :t, clamp(socket.assigns.replay, at)), else: socket)}
  end

  defp load(socket, from, to, at) do
    socket = assign_sessions(socket)
    server_id = socket.assigns.server.id
    {first, last} = {DateTime.from_unix!(from), DateTime.from_unix!(to)}
    last = visible_until(last, socket.assigns.hidden_since)

    {:noreply,
     socket
     |> assign(key: {from, to}, loading?: true, playing?: false, missing?: false)
     |> start_async(:load, fn ->
       {Geofences.replay(server_id, first, last),
        Geofences.events_between(server_id, first, last), at}
     end)}
  end

  # A stretch asked for by its address ends before what is not shown.
  defp visible_until(last, nil), do: last

  defp visible_until(last, hidden_since),
    do: Enum.min([last, DateTime.add(hidden_since, -1)], DateTime)

  @impl Phoenix.LiveView
  def handle_async(:load, {:ok, {nil, _events, _at}}, socket),
    do: {:noreply, assign(socket, replay: nil, loading?: false, missing?: true)}

  def handle_async(:load, {:ok, {replay, events, at}}, socket) do
    layer = Maps.layer(socket.assigns.server.game, replay.layer) || Maps.layer(:hll, replay.layer)
    times = replay.frames |> Enum.map(&elem(&1, 0)) |> List.to_tuple()

    replay = %{
      layer: layer,
      layer_id: replay.layer,
      frames: List.to_tuple(replay.frames),
      times: times,
      spawns: Map.get(replay, :spawns, []),
      first: elem(times, 0),
      last: elem(times, tuple_size(times) - 1)
    }

    {:noreply,
     socket
     |> assign(replay: replay, events: events, loading?: false)
     |> assign(:t, clamp(replay, at || replay.first))}
  end

  def handle_async(:load, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, replay: nil, loading?: false, missing?: true)}

  defp clamp(nil, _at), do: nil
  defp clamp(replay, at), do: at |> max(replay.first) |> min(replay.last)

  @impl Phoenix.LiveView
  def handle_event("play", _params, %{assigns: %{replay: %{}}} = socket) do
    playing? = not socket.assigns.playing?
    # Played to the end: start over.
    socket =
      if playing? and socket.assigns.t >= socket.assigns.replay.last,
        do: assign(socket, :t, socket.assigns.replay.first),
        else: socket

    if playing?, do: Process.send_after(self(), :tick, @tick_ms)
    {:noreply, assign(socket, :playing?, playing?)}
  end

  def handle_event("speed", %{"value" => speed}, socket) do
    case Integer.parse(speed) do
      {speed, ""} when speed in @speeds -> {:noreply, assign(socket, :speed, speed)}
      _bad -> {:noreply, socket}
    end
  end

  def handle_event("seek", %{"t" => t}, socket) do
    case Integer.parse(t) do
      {t, _rest} -> {:noreply, assign(socket, :t, clamp(socket.assigns.replay, t))}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("step", %{"by" => by}, %{assigns: %{replay: %{}}} = socket) do
    case Integer.parse(by) do
      {by, ""} ->
        {:noreply, assign(socket, :t, clamp(socket.assigns.replay, socket.assigns.t + by))}

      _bad ->
        {:noreply, socket}
    end
  end

  def handle_event("follow", %{"id" => id}, socket) do
    id = if id == socket.assigns.follow, do: nil, else: id
    {:noreply, push_patch(socket, to: replay_path(socket.assigns, player: id))}
  end

  def handle_event("labels", _params, socket), do: {:noreply, update(socket, :labels?, &(!&1))}

  def handle_event("search", %{"q" => query}, socket),
    do: {:noreply, assign(socket, :query, String.trim(query))}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_info(:tick, %{assigns: %{playing?: true, replay: %{} = replay}} = socket) do
    t = socket.assigns.t + div(socket.assigns.speed * @tick_ms, 1000)

    if t >= replay.last do
      {:noreply, assign(socket, t: replay.last, playing?: false)}
    else
      Process.send_after(self(), :tick, @tick_ms)
      {:noreply, assign(socket, :t, t)}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp replay_path(assigns, overrides) do
    {from, to} = assigns.key

    query =
      [from: from, to: to, at: assigns.t, player: Keyword.get(overrides, :player, assigns.follow)]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    ~p"/servers/#{assigns.server.id}/replay?#{query}"
  end

  # ── The frame shown ────────────────────────────────────────────────────────

  @doc false
  # The index of the last frame at or before `t` (the first one before it).
  def frame_index(times, t), do: search(times, t, 0, tuple_size(times) - 1)

  defp search(_times, _t, low, high) when low >= high, do: max(low, 0)

  defp search(times, t, low, high) do
    mid = div(low + high + 1, 2)

    if elem(times, mid) <= t,
      do: search(times, t, mid, high),
      else: search(times, t, low, mid - 1)
  end

  defp view(%{replay: %{layer: %{} = layer} = replay, t: t} = assigns) do
    index = frame_index(replay.times, t)
    {at, players} = elem(replay.frames, index)
    query = String.downcase(assigns.query)

    players =
      for player <- players do
        found? =
          player.id == assigns.follow or
            (query != "" and String.contains?(String.downcase(player.name || ""), query))

        player |> Map.put(:href, ~p"/players/#{player.id}") |> Map.put(:prohibited?, found?)
      end

    %{
      layer: layer,
      at: at,
      players: players,
      trail: trail(replay, index, assigns.follow),
      marks: marks(assigns.events, t),
      spawns: Spawns.points(replay.spawns, layer, t)
    }
  end

  defp view(_assigns), do: nil

  # Where the followed player went over the last two minutes.
  defp trail(_replay, _index, nil), do: []

  defp trail(replay, index, id) do
    since = elem(replay.times, index) - @trail_seconds

    index..0//-1
    |> Enum.take_while(&(elem(replay.times, &1) >= since))
    |> Enum.flat_map(fn i ->
      {_at, players} = elem(replay.frames, i)

      case Enum.find(players, &(&1.id == id)) do
        %{position: {x, y, _z}} -> [{x, y}]
        nil -> []
      end
    end)
    |> Enum.reverse()
  end

  # The events of the last half minute that have a place.
  defp marks(events, t) do
    for event <- events,
        is_number(event.x) and is_number(event.y),
        at = DateTime.to_unix(event.inserted_at),
        at <= t and at > t - @mark_seconds,
        do: %{
          position: {event.x, event.y},
          label: "#{event.player_name} · #{Text.event_kind(event.kind)}"
        }
  end

  defp clock(seconds) do
    seconds = max(seconds, 0)
    minutes = div(seconds, 60)
    "#{minutes}:#{seconds |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")}"
  end

  defp side(players, team),
    do: players |> Enum.filter(&(&1.team == team)) |> Enum.sort_by(&(&1.name || ""))

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns = assign(assigns, view: view(assigns), speeds: @speeds)

    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      current_path={@current_path}
      nav={assigns[:nav]}
      page_title={@page_title}
      page_subtitle={gettext("A recorded match on the map, ten seconds at a time")}
    >
      <:actions>
        <.pill_button
          :if={@key}
          id="replay-list"
          patch={~p"/servers/#{@server.id}/replay"}
          icon="hero-list-bullet"
        >
          {gettext("Recorded matches")}
        </.pill_button>
        <.pill_button
          id="replay-live-map"
          navigate={~p"/servers/#{@server.id}/live-map"}
          icon="hero-map"
        >
          {gettext("Live map")}
        </.pill_button>
      </:actions>

      <p
        :if={not @recording?}
        id="replay-off"
        class="rounded-2xl bg-warning/10 px-4 py-3 text-sm text-warning"
      >
        {gettext(
          "Recording is off on this server: turn on \"Record the matches to replay them on the map\" in the map areas settings."
        )}
      </p>

      <p
        :if={@hidden_since}
        id="replay-in-progress"
        class="rounded-2xl bg-secondary px-4 py-3 text-sm text-subtle"
      >
        {gettext("The match being played can be replayed once it ends.")}
      </p>

      <p
        :if={@missing?}
        id="replay-missing"
        class="rounded-2xl bg-secondary px-4 py-3 text-sm text-subtle"
      >
        {gettext("Nothing was recorded at that time.")}
      </p>

      <%= cond do %>
        <% @loading? -> %>
          <div class="flex aspect-[2/1] w-full items-center justify-center rounded-[1.75rem] bg-base-100 text-sm text-subtle">
            {gettext("Loading the recording...")}
          </div>
        <% @view -> %>
          <.player_view {assigns} />
        <% @replay -> %>
          <p class="text-sm text-error">{gettext("This map is not known: it cannot be drawn.")}</p>
        <% true -> %>
          <.session_list sessions={@sessions} server={@server} />
      <% end %>
    </Layouts.app>
    """
  end

  defp player_view(assigns) do
    ~H"""
    <div class="grid items-start gap-4 lg:grid-cols-[minmax(0,1fr)_minmax(0,22rem)]">
      <section
        id="replay"
        class="flex min-w-0 flex-col gap-3 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
      >
        <div class="flex flex-wrap items-center gap-3">
          <span class="text-sm text-subtle">
            <strong class="font-semibold text-base-content">{Text.layer(@view.layer)}</strong>
            ·
            <.local_time id="replay-start" at={DateTime.from_unix!(@replay.first)} format="datetime" />
          </span>
          <span class="flex-1"></span>
          <form id="replay-search" phx-change="search" class="w-44">
            <input
              type="search"
              name="q"
              value={@query}
              placeholder={gettext("Find a player")}
              class="h-9 w-full rounded-full border border-base-300 bg-base-100 px-3 text-sm"
              autocomplete="off"
            />
          </form>
          <label class="flex items-center gap-2 text-[0.8125rem] text-subtle">
            <input
              id="replay-labels"
              type="checkbox"
              checked={@labels?}
              phx-click="labels"
              class="size-4 accent-[var(--color-primary)]"
            />
            {gettext("Names")}
          </label>
        </div>

        <.map_canvas
          id="replay-canvas"
          layer={@view.layer}
          players={@view.players}
          trail={@view.trail}
          marks={@view.marks}
          spawns={@view.spawns}
          labels={@labels?}
        />

        <div id="replay-controls" class="flex flex-col gap-2">
          <form id="replay-seek" phx-change="seek">
            <input
              type="range"
              name="t"
              min={@replay.first}
              max={@replay.last}
              step="10"
              value={@t}
              aria-label={gettext("Time")}
              class="w-full accent-[var(--color-primary)]"
            />
          </form>
          <div class="flex flex-wrap items-center gap-2">
            <.pill_button
              id="replay-back"
              type="button"
              phx-click="step"
              phx-value-by="-60"
              icon="hero-backward"
              aria-label={gettext("One minute back")}
            >
              1 min
            </.pill_button>
            <.pill_button
              id="replay-play"
              type="button"
              phx-click="play"
              primary
              icon={if @playing?, do: "hero-pause", else: "hero-play"}
            >
              {if @playing?, do: gettext("Pause"), else: gettext("Play")}
            </.pill_button>
            <.pill_button
              id="replay-forward"
              type="button"
              phx-click="step"
              phx-value-by="60"
              icon="hero-forward"
              aria-label={gettext("One minute forward")}
            >
              1 min
            </.pill_button>
            <span id="replay-clock" class="ml-1 font-semibold tabular-nums">
              {clock(@view.at - @replay.first)} / {clock(@replay.last - @replay.first)}
            </span>
            <span class="flex-1"></span>
            <span class="flex items-center gap-1.5">
              <span class="text-xs text-muted">{gettext("Speed")}</span>
              <button
                :for={speed <- @speeds}
                id={"replay-speed-#{speed}"}
                type="button"
                phx-click="speed"
                value={speed}
                class={[
                  "rounded-full px-2.5 py-1 text-xs font-semibold tabular-nums",
                  if(speed == @speed,
                    do: "bg-primary text-primary-content",
                    else: "bg-secondary text-subtle"
                  )
                ]}
              >
                {speed}x
              </button>
            </span>
          </div>
        </div>
        <p class="text-xs text-muted">
          {gettext(
            "Click a name on the right to follow a player with their last two minutes. Map area events show on the map for half a minute. Garrisons (flag) and outposts (triangle) are deduced from where each side spawned."
          )}
        </p>
      </section>

      <div class="flex flex-col gap-4">
        <section
          :if={@events != []}
          id="replay-events"
          class="flex flex-col gap-2 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
        >
          <h2 class="font-display text-lg font-semibold">{gettext("Map areas")}</h2>
          <ul class="flex max-h-64 flex-col gap-1 overflow-y-auto">
            <li :for={event <- @events}>
              <button
                type="button"
                phx-click="seek"
                phx-value-t={DateTime.to_unix(event.inserted_at) - 5}
                data-event={event.kind}
                class="flex w-full items-baseline gap-2 rounded-lg px-2 py-1 text-left text-[0.8125rem] hover:bg-secondary"
              >
                <span class="tabular-nums text-muted">
                  {clock(DateTime.to_unix(event.inserted_at) - @replay.first)}
                </span>
                <span class="min-w-0 flex-1 truncate">
                  {event.player_name || event.geofence_name} {Text.event_kind(event.kind)}
                  <span :if={event.simulated} class="text-xs text-muted">({gettext("test")})</span>
                </span>
              </button>
            </li>
          </ul>
        </section>

        <section
          id="replay-players"
          class="flex flex-col gap-4 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
        >
          <div :for={team <- [:allies, :axis]} class="flex flex-col gap-1">
            <h2 class={[
              "font-display text-lg font-semibold",
              if(team == :allies, do: "text-allies", else: "text-axis")
            ]}>
              {if team == :allies, do: gettext("Allies"), else: gettext("Axis")}
              <span class="text-sm font-normal text-muted">
                {Enum.count(@view.players, &(&1.team == team))}
              </span>
            </h2>
            <button
              :for={player <- side(@view.players, team)}
              type="button"
              phx-click="follow"
              phx-value-id={player.id}
              data-replay-player={player.name}
              class={[
                "flex items-center gap-2 rounded-lg px-2 py-0.5 text-left text-[0.8125rem] hover:bg-secondary",
                player.id == @follow && "bg-primary/15 font-semibold"
              ]}
            >
              <span class="min-w-0 flex-1 truncate">{player.name}</span>
              <span class="text-xs text-subtle">
                {player.squad}{player.role && " · #{Text.role_name(player.role)}"}
              </span>
            </button>
          </div>
        </section>
      </div>
    </div>
    """
  end

  attr :sessions, :list, required: true
  attr :server, :map, required: true

  defp session_list(assigns) do
    ~H"""
    <section id="replay-sessions" class="flex flex-col gap-3 rounded-[1.75rem] bg-base-100 p-4 sm:p-5">
      <h2 class="font-display text-lg font-semibold">{gettext("Recorded matches")}</h2>
      <p :if={@sessions == []} class="text-sm text-subtle">
        {gettext("Nothing recorded in the last 7 days.")}
      </p>
      <.link
        :for={{session, i} <- Enum.with_index(@sessions)}
        id={"replay-session-#{i}"}
        patch={
          ~p"/servers/#{@server.id}/replay?#{[from: DateTime.to_unix(session.from), to: DateTime.to_unix(session.to)]}"
        }
        class="flex flex-wrap items-center gap-3 rounded-xl bg-secondary px-4 py-3 hover:bg-base-300"
      >
        <.icon name="hero-play" class="size-4 text-primary" />
        <span class="font-semibold">{Text.layer(Maps.layer(:hll, session.layer))
        |> blank_layer(session.layer)}</span>
        <.local_time
          id={"replay-session-#{i}-from"}
          at={session.from}
          format="datetime"
          class="text-sm text-subtle"
        />
        <span class="text-sm text-muted">
          {gettext("%{minutes} min", minutes: div(DateTime.diff(session.to, session.from), 60))}
        </span>
      </.link>
    </section>
    """
  end

  defp blank_layer("", id), do: id
  defp blank_layer(name, _id), do: name
end
