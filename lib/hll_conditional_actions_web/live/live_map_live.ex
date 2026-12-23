defmodule HllConditionalActionsWeb.LiveMapLive do
  @moduledoc """
  The map a server is playing, with every player where they stand, read
  from CRCON every few seconds while the page is open: for moderating a
  report ("he was camping the spawn") without joining the game.

  The players are listed by side and squad, with their role; a click on
  one, on the map or in the list, opens their page. The map areas that are
  on are drawn too.

  With `SHOW_PLAYERS_ON_MAP` off (`Geofences.show_players?/0`, the default)
  the map has only the areas: no players, garrisons or outposts, and the
  list does not tell who is on the spawn screen.
  """

  use HllConditionalActionsWeb, :live_view

  on_mount {HllConditionalActionsWeb.UserAuth, {:ensure_permission, :view_rules}}

  alias HllConditionalActions.Geofence
  alias HllConditionalActions.Geofence.Maps
  alias HllConditionalActions.Geofences
  alias HllConditionalActions.Geofences.Fence
  alias HllConditionalActions.Geofences.Live
  alias HllConditionalActions.Geofences.Watcher
  alias HllConditionalActions.Servers
  alias HllConditionalActionsWeb.GeofenceLive.Text

  import HllConditionalActionsWeb.CommunityComponents, only: [pill_button: 1]
  import HllConditionalActionsWeb.GeofenceLive.MapCanvas, only: [map_canvas: 1]

  @poll_ms 3_000

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    user = socket.assigns.current_user

    case Enum.find(Servers.list_servers_for(user), &(to_string(&1.id) == params["server_id"])) do
      nil ->
        {:ok, push_navigate(socket, to: ~p"/")}

      server ->
        if connected?(socket), do: send(self(), :poll)

        {:ok,
         socket
         |> assign(:page_title, gettext("Live map"))
         |> assign(:server, server)
         |> assign(:fences, Geofences.list_fences(server.id))
         |> assign(:show_players?, Geofences.show_players?())
         |> assign(reading: nil, polling?: false, labels?: false, query: "")}
    end
  end

  @impl Phoenix.LiveView
  def handle_event("labels", _params, socket), do: {:noreply, update(socket, :labels?, &(!&1))}

  def handle_event("search", %{"q" => query}, socket),
    do: {:noreply, assign(socket, :query, String.trim(query))}

  @impl Phoenix.LiveView
  def handle_info(:poll, %{assigns: %{polling?: false, server: server}} = socket) do
    {:noreply, socket |> assign(:polling?, true) |> start_async(:read, fn -> read(server) end)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_async(:read, result, socket) do
    reading =
      case result do
        {:ok, reading} -> reading
        {:exit, reason} -> %{game: nil, players: [], error: inspect(reason), spawns: nil}
      end

    Process.send_after(self(), :poll, @poll_ms)
    {:noreply, assign(socket, reading: reading, polling?: false)}
  end

  defp read(server) do
    with {:ok, game} <- Live.game(server),
         {:ok, players} <- Live.players(server) do
      %{game: game, players: players, error: nil, spawns: spawns(server, game)}
    else
      {:error, error} -> %{game: nil, players: [], error: error, spawns: nil}
    end
  end

  # The watcher's spawn points, while it reads this layer: nil when it does
  # not read positions.
  defp spawns(server, game) do
    case Watcher.spawns(server.id) do
      %{layer: layer, points: points} when layer == game.layer -> points
      _not_reading -> nil
    end
  end

  # ── What the page shows ────────────────────────────────────────────────────

  defp view(%{reading: %{game: %{layer: id}} = reading} = assigns) when is_binary(id) do
    case Maps.layer(assigns.server.game, id) || Maps.layer(:hll, id) do
      nil ->
        nil

      layer ->
        now = DateTime.utc_now()

        zones =
          for fence <- assigns.fences,
              Fence.active?(fence, now, reading.game),
              boundary = Fence.boundary(fence),
              team <- [:allies, :axis],
              {:ok, resolved} <- [Geofence.resolve(boundary, layer, team)],
              zone <- resolved.zones,
              uniq: true,
              do: %{mode: zone.mode, rects: zone.rects, style: :normal}

        Map.merge(%{layer: layer, zones: zones}, on_the_map(assigns, reading))
    end
  end

  defp view(_assigns), do: nil

  # The players and the spawn points, when they may be shown.
  defp on_the_map(%{show_players?: false}, _reading), do: %{players: [], spawns: []}

  defp on_the_map(%{query: query}, reading) do
    query = String.downcase(query)

    players =
      for player <- reading.players, Live.placed?(player) do
        found? = query != "" and String.contains?(String.downcase(player.name || ""), query)
        player |> Map.put(:href, ~p"/players/#{player.id}") |> Map.put(:prohibited?, found?)
      end

    %{players: players, spawns: reading[:spawns] || []}
  end

  # Side, then squad, then the players in it.
  defp squads(players, team) do
    players
    |> Enum.filter(&(&1.team == team))
    |> Enum.group_by(&(&1.squad || ""))
    |> Enum.sort_by(fn {squad, _players} -> {squad == "", squad} end)
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns = assign(assigns, :view, view(assigns))

    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      current_path={@current_path}
      nav={assigns[:nav]}
      page_title={@page_title}
      page_subtitle={
        if @show_players?,
          do: gettext("Where every player stands, read from CRCON every few seconds"),
          else: gettext("The map the server is on, with its areas and squads")
      }
    >
      <:actions>
        <.pill_button
          id="live-map-replay"
          navigate={~p"/servers/#{@server.id}/replay"}
          icon="hero-play"
        >
          {gettext("Replay")}
        </.pill_button>
      </:actions>
      <div class="grid items-start gap-4 lg:grid-cols-[minmax(0,1fr)_minmax(0,22rem)]">
        <section
          id="live-map"
          class="flex min-w-0 flex-col gap-3 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
        >
          <div class="flex flex-wrap items-center gap-3">
            <span class="text-sm text-subtle">
              <%= if @view do %>
                <strong class="font-semibold text-base-content">{Text.layer(@view.layer)}</strong>
                <span :if={@reading.game.allied_score} class="tabular-nums">
                  · {@reading.game.allied_score} - {@reading.game.axis_score}
                </span>
              <% else %>
                {gettext("Reading what %{server} is playing...", server: @server.name)}
              <% end %>
            </span>
            <span class="flex-1"></span>
            <form :if={@show_players?} id="live-map-search" phx-change="search" class="w-44">
              <input
                type="search"
                name="q"
                value={@query}
                placeholder={gettext("Find a player")}
                class="h-9 w-full rounded-full border border-base-300 bg-base-100 px-3 text-sm"
                autocomplete="off"
              />
            </form>
            <label
              :if={@show_players?}
              class="flex items-center gap-2 text-[0.8125rem] text-subtle"
            >
              <input
                id="live-map-labels"
                type="checkbox"
                checked={@labels?}
                phx-click="labels"
                class="size-4 accent-[var(--color-primary)]"
              />
              {gettext("Names")}
            </label>
          </div>
          <p :if={@reading && @reading.error} class="text-sm text-error">
            {gettext("Could not read the server: %{error}", error: @reading.error)}
          </p>
          <%= if @view do %>
            <.map_canvas
              id="live-map-canvas"
              layer={@view.layer}
              zones={@view.zones}
              players={@view.players}
              spawns={@view.spawns}
              labels={@labels?}
            />
            <p
              :if={@show_players? and @reading.spawns == nil}
              id="live-map-no-spawns"
              class="text-xs text-muted"
            >
              {gettext(
                "Garrisons and outposts show while the module reads the positions: an area on, or \"Keep reading positions with no area on\" or \"Record the matches\" in the map areas settings."
              )}
            </p>
            <p
              :if={@show_players? and @reading.spawns != nil}
              id="live-map-spawns"
              class="text-xs text-muted"
            >
              {gettext(
                "Garrisons (flag) and outposts (triangle): deduced from where each side spawned over the last ten minutes, faded when unused for three. A garrison only one squad has used reads as an outpost."
              )}
            </p>
            <p :if={!@show_players?} id="live-map-hidden" class="text-xs text-muted">
              {Text.players_hidden()}
            </p>
            <p :if={@show_players?} class="text-xs text-muted">
              {gettext(
                "Click a player to open their page. A found player is ringed. Players on the spawn screen are not on the map."
              )}
            </p>
          <% else %>
            <div class="flex aspect-square w-full items-center justify-center rounded-2xl bg-secondary text-sm text-subtle">
              {gettext("Reading the map the server is on...")}
            </div>
          <% end %>
        </section>

        <section
          id="live-map-squads"
          class="flex flex-col gap-4 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
        >
          <div :for={team <- [:allies, :axis]} class="flex flex-col gap-2">
            <h2 class={[
              "font-display text-lg font-semibold",
              if(team == :allies, do: "text-allies", else: "text-axis")
            ]}>
              {if team == :allies, do: gettext("Allies"), else: gettext("Axis")}
              <span class="text-sm font-normal text-muted">
                {if @reading, do: Enum.count(@reading.players, &(&1.team == team)), else: 0}
              </span>
            </h2>
            <div
              :for={{squad, players} <- squads((@reading && @reading.players) || [], team)}
              class="flex flex-col gap-0.5 rounded-xl bg-secondary px-3 py-2"
            >
              <span class="text-xs font-semibold uppercase tracking-wide text-muted">
                {if squad == "", do: gettext("No squad"), else: squad}
              </span>
              <.link
                :for={player <- Enum.sort_by(players, &(&1.name || ""))}
                navigate={~p"/players/#{player.id}"}
                data-squad-player={player.name}
                class="flex items-center gap-2 text-[0.8125rem] hover:underline"
              >
                <span class={[
                  "min-w-0 flex-1 truncate",
                  @show_players? && !Live.placed?(player) && "text-muted"
                ]}>
                  {player.name}
                </span>
                <span class="text-xs text-subtle">{player.role && Text.role_name(player.role)}</span>
              </.link>
            </div>
          </div>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
