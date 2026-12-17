defmodule HllConditionalActionsWeb.GeofenceLive.Index do
  @moduledoc """
  Map areas (`HllConditionalActions.Geofences`): each server's areas, the
  watcher's status, test mode, and what the areas did or would have done.

  An area of one zone is edited with simple fields and on the map
  (`GeofenceLive.MapCanvas`): clicks pick cells and sectors, a drag draws a
  rectangle. Several zones are edited as the boundary's JSON. The map can
  also show every player live, read from CRCON while the page is open.
  """

  use HllConditionalActionsWeb, :live_view

  on_mount {HllConditionalActionsWeb.UserAuth, {:ensure_permission, :view_rules}}

  alias HllConditionalActions.Accounts
  alias HllConditionalActions.Features
  alias HllConditionalActions.Geofence
  alias HllConditionalActions.Geofence.Boundary
  alias HllConditionalActions.Geofence.Grid
  alias HllConditionalActions.Geofence.Maps
  alias HllConditionalActions.Geofence.Rect
  alias HllConditionalActions.Geofences
  alias HllConditionalActions.Geofences.Fence
  alias HllConditionalActions.Geofences.Live
  alias HllConditionalActions.Rules.Exemptions
  alias HllConditionalActions.Servers

  import HllConditionalActionsWeb.GeofenceLive.MapCanvas, only: [map_canvas: 1]

  @events 100
  @tools ~w(cell ninth sector rect)
  @live_ms 3_000

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    ids = Enum.map(Servers.list_servers_for(user), & &1.id)
    installed = Features.installed_by_server(ids)

    servers =
      user
      |> Servers.list_servers_for()
      |> Enum.filter(&MapSet.member?(Map.get(installed, &1.id, MapSet.new()), :geofence))

    {:ok,
     socket
     |> assign(:page_title, gettext("Map areas"))
     |> assign(:servers, servers)
     |> assign(:can_manage?, Accounts.can?(user, :manage_rules))
     |> assign(:maps, map_options())
     |> assign(:server, nil)
     |> assign(:editing, nil)
     |> assign(:form, nil)
     |> assign(:simple?, true)
     |> assign(zone: nil, fence_params: %{}, json_text: "", tool: "cell")
     |> assign(preview_layer: "kursk_warfare", preview_team: :allies)
     |> assign(live?: false, follow_live?: false, polling?: false, live: nil)
     |> stream(:events, [])}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _url, socket) do
    server = pick_server(socket.assigns.servers, params["server"])
    previous = socket.assigns.server

    socket =
      if server && (is_nil(previous) or previous.id != server.id) do
        if previous && connected?(socket), do: unsubscribe(previous.id)
        if connected?(socket), do: Geofences.subscribe(server.id)

        socket
        |> assign(:server, server)
        |> assign(:editing, nil)
        |> assign(:form, nil)
        |> assign(live?: false, live: nil)
        |> load()
        |> then(&assign(&1, :preview_layer, default_layer(&1.assigns.status)))
        |> stream(:events, Geofences.list_events(server.id, limit: @events), reset: true)
      else
        assign(socket, :server, server)
      end

    {:noreply, socket}
  end

  defp unsubscribe(server_id),
    do: Phoenix.PubSub.unsubscribe(HllConditionalActions.PubSub, "geofences:#{server_id}")

  defp load(%{assigns: %{server: nil}} = socket), do: socket

  defp load(socket) do
    server = socket.assigns.server
    settings = Geofences.get_settings(server.id)

    socket
    |> assign(:fences, Geofences.list_fences(server.id))
    |> assign(:settings, settings)
    |> assign(:settings_form, to_form(Geofences.change_settings(settings), as: :settings))
    |> assign(:status, Geofences.status(server.id))
    |> assign(:now, DateTime.utc_now())
  end

  # ── Events ─────────────────────────────────────────────────────────────────

  @impl Phoenix.LiveView
  def handle_event("new", _params, socket) do
    if socket.assigns.can_manage? do
      fence = %Fence{
        server_id: socket.assigns.server.id,
        message:
          gettext("{area}: forbidden area. Leave within {seconds} seconds or you will be killed."),
        exemptions: %Exemptions{},
        boundary: %{
          "id" => "area",
          "zones" => [%{"id" => "area", "mode" => "deny", "sectors" => [5]}]
        }
      }

      {:noreply, edit(socket, fence)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("edit", %{"id" => id}, socket) do
    case socket.assigns.can_manage? && Geofences.get_fence(socket.assigns.server.id, id) do
      %Fence{} = fence -> {:noreply, edit(socket, fence)}
      _other -> {:noreply, socket}
    end
  end

  def handle_event("cancel", _params, socket),
    do: {:noreply, assign(socket, editing: nil, form: nil)}

  def handle_event("validate", %{"fence" => params}, socket),
    do: {:noreply, socket |> take_params(params) |> rebuild(:validate)}

  def handle_event("save", %{"fence" => params}, socket) do
    if socket.assigns.can_manage? do
      socket = take_params(socket, params)
      attrs = fence_attrs(socket.assigns)
      fence = socket.assigns.editing

      result =
        if fence.id,
          do: Geofences.update_fence(fence, attrs),
          else: Geofences.create_fence(socket.assigns.server.id, attrs)

      case result do
        {:ok, _fence} ->
          {:noreply,
           socket
           |> put_flash(:info, gettext("Map area saved."))
           |> assign(editing: nil, form: nil)
           |> load()}

        {:error, changeset} ->
          {:noreply, assign(socket, :form, to_form(changeset, as: :fence))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("as_json", _params, socket) do
    %{zone: zone, fence_params: params, editing: fence} = socket.assigns
    json = zone |> zone_boundary(params["key"] || fence.key) |> Jason.encode!(pretty: true)
    {:noreply, socket |> assign(simple?: false, json_text: json) |> rebuild(nil)}
  end

  def handle_event("delete", %{"id" => id}, socket) do
    with true <- socket.assigns.can_manage?,
         %Fence{} = fence <- Geofences.get_fence(socket.assigns.server.id, id) do
      {:ok, _} = Geofences.delete_fence(fence)
      {:noreply, socket |> put_flash(:info, gettext("Map area deleted.")) |> load()}
    else
      _other -> {:noreply, socket}
    end
  end

  def handle_event("toggle", %{"id" => id}, socket) do
    with true <- socket.assigns.can_manage?,
         %Fence{} = fence <- Geofences.get_fence(socket.assigns.server.id, id) do
      {:ok, _} = Geofences.update_fence(fence, %{enabled: !fence.enabled})
      {:noreply, load(socket)}
    else
      _other -> {:noreply, socket}
    end
  end

  def handle_event("turn_on", %{"key" => key}, socket) do
    if socket.assigns.can_manage?,
      do: Geofences.activate(socket.assigns.server.id, key, 30)

    {:noreply, load(socket)}
  end

  def handle_event("turn_off", %{"key" => key}, socket) do
    if socket.assigns.can_manage?,
      do: Geofences.deactivate(socket.assigns.server.id, key)

    {:noreply, load(socket)}
  end

  def handle_event("save_settings", %{"settings" => attrs}, socket) do
    if socket.assigns.can_manage? do
      case Geofences.save_settings(socket.assigns.settings, attrs) do
        {:ok, _settings} ->
          {:noreply, socket |> put_flash(:info, gettext("Settings saved.")) |> load()}

        {:error, changeset} ->
          {:noreply, assign(socket, :settings_form, to_form(changeset, as: :settings))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("refresh_status", _params, socket), do: {:noreply, load(socket)}

  # ── The map ──

  def handle_event("preview", %{"preview" => preview}, socket) do
    layer = if Maps.layer(:hll, preview["layer"]), do: preview["layer"]
    team = if preview["team"] == "axis", do: :axis, else: :allies

    {:noreply,
     assign(socket,
       preview_layer: layer || socket.assigns.preview_layer,
       preview_team: team
     )}
  end

  def handle_event("follow_live", _params, socket) do
    case socket.assigns.live do
      %{layer: layer} when is_binary(layer) ->
        if Maps.layer(:hll, layer),
          do: {:noreply, assign(socket, :preview_layer, layer)},
          else: {:noreply, socket}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("tool", %{"tool" => tool}, socket) when tool in @tools,
    do: {:noreply, assign(socket, :tool, tool)}

  def handle_event("live", _params, socket) do
    live? = !socket.assigns.live?
    if live? and connected?(socket), do: send(self(), :poll_live)
    {:noreply, assign(socket, live?: live?, follow_live?: live?)}
  end

  def handle_event("map_click", %{"x" => x, "y" => y}, socket) do
    if map_editable?(socket.assigns) do
      {:noreply, socket |> update_zone(&click(&1, socket.assigns, {x, y})) |> rebuild(:validate)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("map_rect", %{"x0" => x0, "y0" => y0, "x1" => x1, "y1" => y1}, socket) do
    if map_editable?(socket.assigns) do
      half = preview_layer(socket.assigns).side_cm / 2
      clamp = &(&1 |> max(-half) |> min(half) |> round())
      rect = [clamp.(min(x0, x1)), clamp.(min(y0, y1)), clamp.(max(x0, x1)), clamp.(max(y0, y1))]

      socket =
        if Enum.at(rect, 2) > Enum.at(rect, 0) and Enum.at(rect, 3) > Enum.at(rect, 1),
          do: socket |> update_zone(&%{&1 | rects: &1.rects ++ [rect]}) |> rebuild(:validate),
          else: socket

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_event("remove_rect", %{"index" => index}, socket) do
    with true <- socket.assigns.can_manage?,
         {i, ""} <- Integer.parse(index) do
      {:noreply,
       socket |> update_zone(&%{&1 | rects: List.delete_at(&1.rects, i)}) |> rebuild(:validate)}
    else
      _other -> {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_info({:geofence_event, event}, socket),
    do: {:noreply, stream_insert(socket, :events, event, at: 0, limit: @events)}

  def handle_info({:geofence_status, server_id, status}, socket) do
    if socket.assigns.server && socket.assigns.server.id == server_id,
      do: {:noreply, assign(socket, status: status, now: DateTime.utc_now())},
      else: {:noreply, socket}
  end

  def handle_info({:geofences_changed, _server_id}, socket) do
    {:noreply,
     socket
     |> assign(:fences, Geofences.list_fences(socket.assigns.server.id))
     |> assign(:now, DateTime.utc_now())}
  end

  def handle_info(
        :poll_live,
        %{assigns: %{live?: true, polling?: false, server: server}} = socket
      )
      when not is_nil(server) do
    {:noreply,
     socket
     |> assign(:polling?, true)
     |> start_async(:live, fn -> read_live(server) end)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_async(:live, result, socket) do
    live =
      case result do
        {:ok, live} -> live
        {:exit, reason} -> %{layer: nil, players: [], error: inspect(reason)}
      end

    if socket.assigns.live?, do: Process.send_after(self(), :poll_live, @live_ms)

    socket =
      if socket.assigns.follow_live? and Maps.layer(:hll, live.layer),
        do: assign(socket, preview_layer: live.layer, follow_live?: false),
        else: socket

    {:noreply, assign(socket, live: live, polling?: false)}
  end

  defp read_live(server) do
    with {:ok, layer} <- Live.layer(server),
         {:ok, players} <- Live.players(server) do
      %{layer: layer, players: Enum.filter(players, &Live.placed?/1), error: nil}
    else
      {:error, error} -> %{layer: nil, players: [], error: error}
    end
  end

  # ── Form ───────────────────────────────────────────────────────────────────

  defp edit(socket, fence) do
    zone = zone_from_boundary(fence.boundary)

    socket
    |> assign(:editing, fence)
    |> assign(:fence_params, %{})
    |> assign(:zone, zone)
    |> assign(:simple?, simple?(fence.boundary))
    |> assign(:json_text, Jason.encode!(fence.boundary || %{}, pretty: true))
    |> follow_scope()
    |> rebuild(nil)
  end

  defp rebuild(socket, action) do
    changeset = Geofences.change_fence(socket.assigns.editing, fence_attrs(socket.assigns))
    changeset = if action, do: Map.put(changeset, :action, action), else: changeset
    assign(socket, :form, to_form(changeset, as: :fence))
  end

  defp fence_attrs(%{simple?: true} = assigns) do
    key = assigns.fence_params["key"] || assigns.editing.key
    Map.put(assigns.fence_params, "boundary", zone_boundary(assigns.zone, key))
  end

  defp fence_attrs(assigns), do: Map.put(assigns.fence_params, "boundary", assigns.json_text)

  defp take_params(socket, params) do
    socket = assign(socket, :fence_params, Map.drop(params, ["zone", "boundary_json"]))

    cond do
      is_map(params["zone"]) ->
        socket |> update_zone(&zone_from_params(params["zone"], &1)) |> follow_scope()

      is_binary(params["boundary_json"]) ->
        assign(socket, :json_text, params["boundary_json"])

      true ->
        socket
    end
  end

  defp update_zone(socket, fun), do: assign(socket, :zone, fun.(socket.assigns.zone))

  # One zone fits the simple fields; several are edited as JSON.
  defp simple?(%{"zones" => [_zone]}), do: true
  defp simple?(_boundary), do: false

  defp zone_from_boundary(boundary) do
    boundary = boundary || %{}

    zone =
      case boundary["zones"] do
        [%{} = first | _] -> first
        _none -> %{}
      end

    %{
      mode: Map.get(zone, "mode") || "deny",
      sectors: zone |> list("sectors") |> Enum.map(&to_string/1),
      cells: zone |> list("cells") |> Enum.join(", "),
      rects: zone |> list("rects") |> Enum.map(fn r -> Enum.map(r, &round/1) end),
      maps: list(boundary, "maps"),
      game_mode: boundary |> list("game_modes") |> List.first("")
    }
  end

  defp zone_from_params(params, zone) do
    %{
      mode: params["mode"] || zone.mode,
      sectors: params |> Map.get("sectors", []) |> List.wrap() |> Enum.reject(&(&1 == "")),
      cells: params["cells"] || "",
      rects: decode_rects(params["rects"], zone.rects),
      maps: params |> Map.get("maps", []) |> List.wrap() |> Enum.reject(&(&1 == "")),
      game_mode: params["game_mode"] || ""
    }
  end

  defp decode_rects(json, fallback) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, rects} when is_list(rects) -> rects
      _other -> fallback
    end
  end

  defp decode_rects(_json, fallback), do: fallback

  defp zone_boundary(zone, key) do
    %{
      "id" => blank_to(key, "area"),
      "game_modes" => if(zone.game_mode == "", do: [], else: [zone.game_mode]),
      "maps" => zone.maps,
      "zones" => [
        %{
          "id" => "area",
          "mode" => zone.mode,
          "sectors" => zone.sectors,
          "cells" => split(zone.cells),
          "rects" => zone.rects
        }
      ]
    }
  end

  defp list(map, key), do: Map.get(map, key) || []

  defp blank_to(value, default) when value in [nil, ""], do: default
  defp blank_to(value, _default), do: value

  defp split(text), do: String.split(text || "", ~r/[\s,;]+/, trim: true)

  # The map follows the maps and game mode the area is limited to.
  defp follow_scope(%{assigns: %{zone: zone}} = socket) do
    layer = preview_layer(socket.assigns)

    fits? =
      (zone.maps == [] or layer.map in zone.maps) and
        (zone.game_mode == "" or layer.mode == zone.game_mode)

    if fits? do
      socket
    else
      map = List.first(zone.maps) || layer.map
      assign(socket, :preview_layer, first_layer(map, zone.game_mode).id)
    end
  end

  defp first_layer(map, mode) do
    candidates =
      Enum.filter(Maps.layers(:hll), &(&1.map == map and (mode == "" or &1.mode == mode)))

    Enum.find(candidates, &(&1.id == "#{map}_warfare")) || List.first(candidates) ||
      Maps.layer(:hll, "#{map}_warfare") || hd(Maps.layers(:hll))
  end

  # ── Map clicks ──

  defp map_editable?(assigns),
    do: assigns.can_manage? and assigns.editing != nil and assigns.simple?

  defp click(zone, assigns, point) do
    layer = preview_layer(assigns)
    point = {point |> elem(0) |> num(), point |> elem(1) |> num()}

    case assigns.tool do
      "cell" -> toggle_cell(zone, layer, point, false)
      "ninth" -> toggle_cell(zone, layer, point, true)
      "sector" -> toggle_sector(zone, layer, assigns.preview_team, point)
      "rect" -> remove_rect_at(zone, point)
    end
  end

  defp num(value) when is_number(value), do: value
  defp num(_value), do: 0

  defp toggle_cell(zone, layer, point, ninth?) do
    case Grid.cell_at(layer, point) do
      nil ->
        zone

      cell ->
        cell = if ninth?, do: cell, else: cell |> String.split(".") |> hd()
        cells = zone.cells |> split() |> Enum.map(&String.upcase/1)

        cells =
          if cell in cells, do: List.delete(cells, cell), else: cells ++ [cell]

        %{zone | cells: Enum.join(cells, ", ")}
    end
  end

  defp toggle_sector(zone, layer, team, point) do
    case layer
         |> Geofence.sectors_from_home(team)
         |> Enum.find_index(&Rect.contains?(&1.bounds, point)) do
      nil ->
        zone

      index ->
        n = to_string(index + 1)

        sectors =
          if n in zone.sectors, do: List.delete(zone.sectors, n), else: zone.sectors ++ [n]

        %{zone | sectors: Enum.sort(sectors)}
    end
  end

  defp remove_rect_at(zone, point) do
    case Enum.find_index(zone.rects, &Rect.contains?(Rect.from_list(&1), point)) do
      nil -> zone
      i -> %{zone | rects: List.delete_at(zone.rects, i)}
    end
  end

  # ── What the map shows ──

  defp preview_layer(assigns), do: Maps.layer(:hll, assigns.preview_layer)

  defp default_layer(status) do
    case status do
      %{layer: id} when is_binary(id) -> if Maps.layer(:hll, id), do: id, else: "kursk_warfare"
      _other -> "kursk_warfare"
    end
  end

  # The areas drawn, and the ones each player is checked against: the area
  # being edited, or every area that is on.
  defp drawn_boundaries(%{editing: %Fence{}} = assigns) do
    boundary =
      if assigns.simple? do
        zone = %{assigns.zone | cells: preview_cells(assigns.zone.cells)}
        zone_boundary(zone, "preview")
      else
        case Jason.decode(assigns.json_text) do
          {:ok, map} -> map
          _other -> nil
        end
      end

    teams = Ecto.Changeset.get_field(assigns.form.source, :teams)
    tolerance = Ecto.Changeset.get_field(assigns.form.source, :tolerance_cm) || 0

    case boundary && Boundary.cast(boundary) do
      {:ok, b} -> [%{boundary: b, teams: teams, tolerance: tolerance}]
      _other -> []
    end
  end

  defp drawn_boundaries(assigns) do
    for fence <- assigns.fences,
        Fence.active?(fence, assigns.now),
        boundary = Fence.boundary(fence),
        do: %{boundary: boundary, teams: fence.teams, tolerance: fence.tolerance_cm}
  end

  defp preview_cells(cells), do: cells |> split() |> Enum.filter(&Grid.valid?/1) |> Enum.join(",")

  defp map_view(assigns) do
    layer = preview_layer(assigns)
    drawn = drawn_boundaries(assigns)

    resolved =
      for area <- drawn,
          do: Geofence.resolve(area.boundary, layer, assigns.preview_team)

    zones = for {:ok, r} <- resolved, zone <- r.zones, do: zone
    reasons = for {:unavailable, reason} <- resolved, do: reason

    live = assigns.live

    {players, other_layer} =
      cond do
        not assigns.live? or is_nil(live) -> {[], nil}
        live.layer != layer.id -> {[], live.layer}
        true -> {Enum.map(live.players, &mark(&1, checks(drawn, layer))), nil}
      end

    %{
      layer: layer,
      zones: zones,
      reasons: Enum.uniq(reasons),
      players: players,
      other_layer: other_layer,
      drawn?: drawn != []
    }
  end

  # Each side's resolved areas, for the sides each area covers.
  defp checks(drawn, layer) do
    for team <- [:allies, :axis], into: %{} do
      resolved =
        for area <- drawn,
            area.teams in ["both", to_string(team), nil],
            {:ok, resolved} <- [Geofence.resolve(area.boundary, layer, team)],
            do: {resolved, area.tolerance}

      {team, resolved}
    end
  end

  defp mark(player, checks) do
    prohibited? =
      Enum.any?(Map.get(checks, player.team, []), fn {resolved, tolerance} ->
        Geofence.evaluate(resolved, player.position, tolerance_cm: tolerance).state == :prohibited
      end)

    Map.put(player, :prohibited?, prohibited?)
  end

  defp layer_options do
    Maps.layers(:hll)
    |> Enum.group_by(& &1.map_name)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {name, layers} ->
      {name,
       layers
       |> Enum.sort_by(& &1.id)
       |> Enum.map(&{layer_label(&1), &1.id})}
    end)
  end

  # "warfare night" for kursk_warfare_night or PHL_L_1944_Warfare_Night.
  defp layer_label(layer) do
    layer.id
    |> String.downcase()
    |> String.replace_prefix("#{layer.map}_", "")
    |> String.replace(~r/^[a-z]{3}_[a-z]_[0-9]{4}_/, "")
    |> String.replace("_", " ")
  end

  defp map_options do
    Maps.layers(:hll)
    |> Enum.uniq_by(& &1.map)
    |> Enum.map(&{&1.map_name, &1.map})
    |> Enum.sort()
  end

  defp pick_server([], _id), do: nil
  defp pick_server(servers, id), do: Enum.find(servers, hd(servers), &(to_string(&1.id) == id))

  defp reason_text(:not_this_layer),
    do: gettext("The area does not apply on this map or mode.")

  defp reason_text(:sector_out_of_range),
    do: gettext("The area uses a sector this map does not have.")

  defp reason_text(_reason), do: gettext("The area cannot be drawn on this map.")

  # ── Render ─────────────────────────────────────────────────────────────────

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      current_path={@current_path}
      nav={assigns[:nav]}
      page_title={@page_title}
      page_subtitle={gettext("Areas of the map players must keep out of")}
    >
      <.empty_state
        :if={@servers == []}
        icon="hero-map"
        title={gettext("No server runs the map areas")}
        description={gettext("Install it from a server's Modules page.")}
      />

      <div :if={@server} class="flex flex-col gap-5">
        <nav :if={length(@servers) > 1} class="flex flex-wrap gap-1.5" aria-label={gettext("Server")}>
          <.link
            :for={server <- @servers}
            patch={~p"/geofences?#{[server: server.id]}"}
            aria-current={server.id == @server.id && "page"}
            class={[
              "rounded-full border px-3 py-1 text-[0.8125rem]",
              if(server.id == @server.id,
                do: "border-base-content bg-base-content font-semibold text-base-100",
                else: "border-base-300 text-subtle hover:text-base-content"
              )
            ]}
          >
            {server.name}
          </.link>
        </nav>

        <.status_card status={@status} settings={@settings} missing={missing_permissions(@server)} />

        <section
          :if={@can_manage?}
          id="geofence-settings"
          class="flex flex-col gap-3 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
        >
          <.form
            for={@settings_form}
            id="geofence-settings-form"
            phx-submit="save_settings"
            class="flex flex-wrap items-end gap-4"
          >
            <.input
              field={@settings_form[:dry_run]}
              type="checkbox"
              label={gettext("Test mode: only record what would happen")}
              no_margin
            />
            <.input
              field={@settings_form[:poll_seconds]}
              type="number"
              min="1"
              max="10"
              label={gettext("Read positions every (seconds)")}
              no_margin
            />
            <.button type="submit" variant="outline" label={gettext("Save")} />
          </.form>
        </section>

        <section
          id="geofence-list"
          class="flex flex-col gap-3 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
        >
          <header class="flex flex-wrap items-center gap-2">
            <h2 class="flex-1 font-display text-lg font-semibold">{gettext("Areas")}</h2>
            <.button
              :if={@can_manage? and is_nil(@form)}
              id="geofence-new"
              type="button"
              color="primary"
              icon="hero-plus"
              phx-click="new"
              label={gettext("New area")}
            />
          </header>

          <p :if={@fences == []} class="text-sm text-subtle">
            {gettext(
              "No area yet. A common first one: the enemy's last sector, turned on by a rule while the server is seeding."
            )}
          </p>

          <ul class="flex flex-col divide-y divide-base-300">
            <li
              :for={fence <- @fences}
              id={"fence-#{fence.id}"}
              class="flex flex-wrap items-center gap-3 py-3"
            >
              <div class="flex min-w-0 flex-1 flex-col gap-0.5">
                <span class="flex items-center gap-2 font-semibold">
                  {fence.name}
                  <code class="rounded bg-base-200 px-1.5 text-xs font-normal text-subtle">
                    {fence.key}
                  </code>
                </span>
                <span class="text-xs text-subtle">
                  {activation_text(fence, @now)} · {action_text(fence)} · {teams_text(fence.teams)}
                </span>
              </div>
              <span class={[
                "rounded-full px-2.5 py-0.5 text-xs font-semibold",
                if(Fence.active?(fence, @now),
                  do: "bg-primary/15 text-primary",
                  else: "bg-base-200 text-subtle"
                )
              ]}>
                {if Fence.active?(fence, @now), do: gettext("On"), else: gettext("Off")}
              </span>
              <div :if={@can_manage?} class="flex flex-wrap gap-1.5">
                <.button
                  :if={
                    fence.activation == "rules" and fence.enabled and not Fence.active?(fence, @now)
                  }
                  type="button"
                  size="xs"
                  variant="outline"
                  phx-click="turn_on"
                  phx-value-key={fence.key}
                  label={gettext("Turn on for 30 min")}
                />
                <.button
                  :if={fence.activation == "rules" and Fence.active?(fence, @now)}
                  type="button"
                  size="xs"
                  variant="outline"
                  phx-click="turn_off"
                  phx-value-key={fence.key}
                  label={gettext("Turn off")}
                />
                <.button
                  type="button"
                  size="xs"
                  variant="outline"
                  phx-click="toggle"
                  phx-value-id={fence.id}
                  label={if fence.enabled, do: gettext("Disable"), else: gettext("Enable")}
                />
                <.button
                  type="button"
                  size="xs"
                  variant="outline"
                  phx-click="edit"
                  phx-value-id={fence.id}
                  label={gettext("Edit")}
                />
                <.button
                  type="button"
                  size="xs"
                  variant="outline"
                  color="danger"
                  phx-click="delete"
                  phx-value-id={fence.id}
                  data-confirm={gettext("Delete this area? Its events stay.")}
                  label={gettext("Delete")}
                />
              </div>
            </li>
          </ul>
        </section>

        <div :if={@form} id="geofence-editor" class="grid items-start gap-5 xl:grid-cols-2">
          <.map_panel
            id="geofence-editor-map"
            view={map_view(assigns)}
            team={@preview_team}
            tool={map_editable?(assigns) && @tool}
            live?={@live?}
            live={@live}
            json?={!@simple?}
          />
          <.fence_form
            form={@form}
            simple?={@simple?}
            maps={@maps}
            zone={@zone}
            boundary_json={@json_text}
            layer={Maps.layer(:hll, @preview_layer)}
          />
        </div>

        <.map_panel
          :if={is_nil(@form)}
          id="geofence-map"
          view={map_view(assigns)}
          team={@preview_team}
          tool={nil}
          live?={@live?}
          live={@live}
          json?={false}
        />

        <section
          id="geofence-events"
          class="flex flex-col gap-3 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
        >
          <header class="flex flex-col gap-1">
            <h2 class="font-display text-lg font-semibold">{gettext("What happened")}</h2>
            <p class="text-sm text-subtle">
              {gettext(
                "The latest %{count} events, live. In test mode they are marked \"test\": nothing reached the game.",
                count: 100
              )}
            </p>
          </header>
          <div class="overflow-x-auto">
            <table class="w-full text-left text-sm">
              <thead class="text-xs text-muted">
                <tr>
                  <th class="py-2 pr-3 font-medium">{gettext("When")}</th>
                  <th class="py-2 pr-3 font-medium">{gettext("Area")}</th>
                  <th class="py-2 pr-3 font-medium">{gettext("What")}</th>
                  <th class="py-2 pr-3 font-medium">{gettext("Player")}</th>
                  <th class="py-2 pr-3 font-medium">{gettext("Where")}</th>
                  <th class="py-2 pr-3 font-medium">{gettext("Detail")}</th>
                </tr>
              </thead>
              <tbody id="geofence-event-rows" phx-update="stream">
                <tr id="geofence-events-empty" class="hidden only:table-row">
                  <td colspan="6" class="py-3 text-subtle">{gettext("Nothing yet.")}</td>
                </tr>
                <tr
                  :for={{dom_id, event} <- @streams.events}
                  id={dom_id}
                  class="border-t border-base-300"
                >
                  <td class="py-2 pr-3">
                    <.local_time id={"#{dom_id}-at"} at={event.inserted_at} format="time" />
                  </td>
                  <td class="py-2 pr-3">{event.geofence_name}</td>
                  <td class="py-2 pr-3">
                    <span class={["font-medium", kind_tone(event.kind)]}>{kind_text(event.kind)}</span>
                    <span
                      :if={event.simulated and event.kind in ~w(warned punished kicked)}
                      class="ml-1 rounded-full bg-warning/15 px-1.5 text-[0.6875rem] text-warning"
                    >
                      {gettext("test")}
                    </span>
                  </td>
                  <td class="py-2 pr-3">{event.player_name}</td>
                  <td class="py-2 pr-3 tabular-nums">{event.cell}</td>
                  <td class="max-w-[22rem] truncate py-2 pr-3 text-subtle" title={event.detail}>
                    {event.detail}
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
      </div>
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :view, :map, required: true
  attr :team, :atom, required: true
  attr :tool, :any, default: nil
  attr :live?, :boolean, required: true
  attr :live, :map, default: nil
  attr :json?, :boolean, default: false

  defp map_panel(assigns) do
    ~H"""
    <section id={@id} class="flex flex-col gap-3 rounded-[1.75rem] bg-base-100 p-4 sm:p-5">
      <header class="flex flex-wrap items-center gap-2">
        <h2 class="flex-1 font-display text-lg font-semibold">{gettext("Map")}</h2>
        <.button
          id={"#{@id}-live"}
          type="button"
          size="sm"
          variant={if @live?, do: "solid", else: "outline"}
          color={if @live?, do: "primary", else: "white"}
          icon="hero-signal"
          phx-click="live"
          label={if @live?, do: gettext("Hide players"), else: gettext("Show players live")}
        />
      </header>

      <form
        id={"#{@id}-controls"}
        phx-change="preview"
        class="grid gap-3 sm:grid-cols-[minmax(0,2fr)_minmax(0,1fr)]"
      >
        <label class="flex flex-col gap-1.5">
          <span class="text-xs text-muted">{gettext("Map and mode")}</span>
          <select
            name="preview[layer]"
            class="h-10 rounded-xl border border-base-300 bg-base-100 px-3 text-sm"
          >
            {Phoenix.HTML.Form.options_for_select(layer_options(), @view.layer.id)}
          </select>
        </label>
        <label class="flex flex-col gap-1.5">
          <span class="text-xs text-muted">{gettext("Sectors counted for")}</span>
          <select
            name="preview[team]"
            class="h-10 rounded-xl border border-base-300 bg-base-100 px-3 text-sm"
          >
            {Phoenix.HTML.Form.options_for_select(
              [{gettext("Allies"), "allies"}, {gettext("Axis"), "axis"}],
              to_string(@team)
            )}
          </select>
        </label>
      </form>

      <div :if={@tool} class="flex flex-col gap-2">
        <div class="flex flex-wrap gap-1" role="group" aria-label={gettext("Drawing tool")}>
          <button
            :for={{tool, label} <- tools()}
            id={"#{@id}-tool-#{tool}"}
            type="button"
            phx-click="tool"
            phx-value-tool={tool}
            aria-pressed={to_string(tool == @tool)}
            class={[
              "rounded-full border px-3 py-1 text-[0.8125rem] transition-colors",
              if(tool == @tool,
                do: "border-base-content bg-base-content font-semibold text-base-100",
                else: "border-base-300 text-subtle hover:text-base-content"
              )
            ]}
          >
            {label}
          </button>
        </div>
        <p class="text-xs text-subtle">{tool_hint(@tool)}</p>
      </div>
      <p :if={@json?} class="text-xs text-subtle">
        {gettext("The map shows the JSON; edit it on the right.")}
      </p>

      <.map_canvas
        id={"#{@id}-canvas"}
        layer={@view.layer}
        team={@team}
        zones={@view.zones}
        players={@view.players}
        tool={@tool}
      />

      <div class="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-subtle">
        <span class="inline-flex items-center gap-1.5">
          <span class="size-2.5 rounded-sm bg-[#ef4444]/60"></span>{gettext("Keep out")}
        </span>
        <span class="inline-flex items-center gap-1.5">
          <span class="size-2.5 rounded-sm bg-[#22c55e]/50"></span>{gettext("Stay inside")}
        </span>
        <span :if={@live?} class="inline-flex items-center gap-1.5">
          <span class="size-2.5 rounded-full bg-[#60a5fa]"></span>{gettext("Allies")}
        </span>
        <span :if={@live?} class="inline-flex items-center gap-1.5">
          <span class="size-2.5 rounded-full bg-[#fb7185]"></span>{gettext("Axis")}
        </span>
        <span :if={@live?} class="inline-flex items-center gap-1.5">
          <span class="size-2.5 rounded-full border-2 border-[#facc15]"></span>{gettext(
            "In a forbidden area"
          )}
        </span>
      </div>

      <p :for={reason <- @view.reasons} class="text-sm text-warning">{reason_text(reason)}</p>
      <p :if={not @view.drawn? and @tool == nil and not @json?} class="text-sm text-subtle">
        {gettext("No area is on right now.")}
      </p>

      <div :if={@live?} id={"#{@id}-live-status"} class="text-sm text-subtle">
        <%= cond do %>
          <% is_nil(@live) -> %>
            {gettext("Reading the players...")}
          <% @live.error -> %>
            <span class="text-error">
              {gettext("Could not read the server: %{error}", error: @live.error)}
            </span>
          <% @view.other_layer -> %>
            {gettext("The players are on %{layer}.", layer: @view.other_layer)}
            <button type="button" phx-click="follow_live" class="text-primary hover:underline">
              {gettext("Show that map")}
            </button>
          <% true -> %>
            {gettext("%{players} players on the map; %{inside} in a forbidden area.",
              players: length(@view.players),
              inside: Enum.count(@view.players, & &1.prohibited?)
            )}
        <% end %>
      </div>
    </section>
    """
  end

  defp tools do
    [
      {"cell", gettext("Cells")},
      {"ninth", gettext("Ninths of a cell")},
      {"sector", gettext("Sectors")},
      {"rect", gettext("Rectangle")}
    ]
  end

  defp tool_hint("cell"), do: gettext("Click a cell to add it to the area or take it out.")
  defp tool_hint("ninth"), do: gettext("Click to add or take out one ninth of a cell.")

  defp tool_hint("sector"),
    do: gettext("Click a sector to add it or take it out, counted for the side picked above.")

  defp tool_hint("rect"),
    do: gettext("Drag to draw a rectangle. Click inside one to remove it.")

  # A drawn rectangle by the cells of its corners, on the map shown.
  defp rect_text([x0, y0, x1, y1], layer) do
    "#{Grid.cell_at(layer, {x0, y0}) || "?"} → #{Grid.cell_at(layer, {x1, y1}) || "?"}"
  end

  defp rect_text(_rect, _layer), do: "?"

  attr :status, :map, default: nil
  attr :settings, :any, required: true
  attr :missing, :list, default: []

  defp status_card(assigns) do
    ~H"""
    <section
      id="geofence-status"
      class="flex flex-col gap-3 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
    >
      <header class="flex flex-wrap items-center gap-2">
        <h2 class="flex-1 font-display text-lg font-semibold">{gettext("Right now")}</h2>
        <span
          :if={@settings.dry_run}
          id="geofence-test-mode"
          class="rounded-full bg-warning/15 px-3 py-1 text-xs font-semibold text-warning"
        >
          {gettext("Test mode: nothing reaches the game")}
        </span>
        <span
          :if={!@settings.dry_run}
          class="rounded-full bg-error/15 px-3 py-1 text-xs font-semibold text-error"
        >
          {gettext("Live: warnings and kills reach the game")}
        </span>
      </header>
      <p class="text-sm text-subtle">{status_text(@status)}</p>
      <p
        :if={@missing != []}
        id="geofence-missing-permissions"
        class="rounded-2xl bg-warning/13 px-4 py-3 text-sm text-warning"
      >
        {gettext("The server's CRCON key lacks what the areas need: %{permissions}.",
          permissions: Enum.join(@missing, ", ")
        )}
      </p>
    </section>
    """
  end

  attr :form, :any, required: true
  attr :simple?, :boolean, required: true
  attr :maps, :list, required: true
  attr :zone, :map, required: true
  attr :boundary_json, :string, required: true
  attr :layer, :any, required: true

  defp fence_form(assigns) do
    ~H"""
    <section
      id="geofence-form-card"
      class="flex flex-col gap-4 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
    >
      <h2 class="font-display text-lg font-semibold">
        {if @form.source.data.id, do: gettext("Edit area"), else: gettext("New area")}
      </h2>
      <.form
        for={@form}
        id="geofence-form"
        phx-change="validate"
        phx-submit="save"
        class="grid gap-4 sm:grid-cols-2"
      >
        <.input field={@form[:name]} label={gettext("Name")} no_margin />
        <.input
          field={@form[:key]}
          label={gettext("Key")}
          help_text={gettext("What rules call it by, such as lastcap.")}
          no_margin
        />

        <fieldset :if={@simple?} class="grid gap-4 sm:col-span-2 sm:grid-cols-2">
          <.input
            name="fence[zone][mode]"
            type="select"
            value={@zone.mode}
            label={gettext("Players must")}
            options={[
              {gettext("keep out of the area"), "deny"},
              {gettext("stay inside the area"), "allow"}
            ]}
            no_margin
          />
          <.input
            name="fence[zone][game_mode]"
            type="select"
            value={@zone.game_mode}
            label={gettext("Game mode")}
            options={[
              {gettext("Any"), ""},
              {gettext("Warfare"), "warfare"},
              {gettext("Offensive"), "offensive"},
              {gettext("Skirmish"), "skirmish"}
            ]}
            no_margin
          />
          <div class="flex flex-col gap-1.5">
            <span class="text-xs text-muted">
              {gettext("Sectors, counted from each side's own (1 = its own, 5 = the enemy's last)")}
            </span>
            <div class="flex gap-3">
              <label :for={n <- 1..5} class="flex items-center gap-1 text-sm">
                <input
                  type="checkbox"
                  name="fence[zone][sectors][]"
                  value={n}
                  checked={to_string(n) in @zone.sectors}
                /> {n}
              </label>
              <input type="hidden" name="fence[zone][sectors][]" value="" />
            </div>
          </div>
          <input type="hidden" name="fence[zone][rects]" value={Jason.encode!(@zone.rects)} />
          <.input
            name="fence[zone][cells]"
            value={@zone.cells}
            label={gettext("Grid cells")}
            help_text={gettext("Such as E5 or E5.7 (numpad), separated by commas.")}
            no_margin
          />
          <label class="flex flex-col gap-1.5 sm:col-span-2">
            <span class="text-xs text-muted">{gettext("Only on these maps (none selected: all)")}</span>
            <select
              name="fence[zone][maps][]"
              multiple
              size="5"
              class="rounded-xl border border-base-300 bg-base-100 p-2 text-sm"
            >
              <option :for={{name, id} <- @maps} value={id} selected={id in @zone.maps}>
                {name}
              </option>
            </select>
          </label>
          <div :if={@zone.rects != []} id="geofence-rects" class="flex flex-col gap-1.5 sm:col-span-2">
            <span class="text-xs text-muted">{gettext("Drawn rectangles")}</span>
            <div class="flex flex-wrap gap-1.5">
              <span
                :for={{rect, i} <- Enum.with_index(@zone.rects)}
                class="inline-flex items-center gap-1 rounded-full bg-base-200 py-0.5 pr-1 pl-2.5 text-xs tabular-nums"
              >
                {rect_text(rect, @layer)}
                <button
                  type="button"
                  phx-click="remove_rect"
                  phx-value-index={i}
                  class="rounded-full p-0.5 text-subtle hover:bg-base-300 hover:text-base-content"
                  aria-label={gettext("Remove rectangle")}
                >
                  <.icon name="hero-x-mark" class="size-3.5" />
                </button>
              </span>
            </div>
          </div>
          <p class="text-xs text-subtle sm:col-span-2">
            <button type="button" phx-click="as_json" class="text-primary hover:underline">
              {gettext("Edit as JSON")}
            </button>
            {gettext("for several zones.")}
          </p>
        </fieldset>

        <.input
          :if={!@simple?}
          name="fence[boundary_json]"
          type="textarea"
          rows="12"
          value={@boundary_json}
          label={gettext("Boundary (JSON)")}
          class="w-full rounded-xl border border-base-300 bg-base-100 p-3 font-mono text-xs sm:col-span-2"
          no_margin
        />
        <p
          :for={error <- Keyword.get_values(@form.errors, :boundary)}
          class="text-sm text-error sm:col-span-2"
        >
          {translate_error(error)}
        </p>

        <.input
          field={@form[:activation]}
          type="select"
          label={gettext("When it is on")}
          options={[
            {gettext("Only while a rule keeps it on"), "rules"},
            {gettext("Always"), "always"}
          ]}
          no_margin
        />
        <.input
          field={@form[:teams]}
          type="select"
          label={gettext("Applies to")}
          options={[
            {gettext("Both sides"), "both"},
            {gettext("Allies only"), "allies"},
            {gettext("Axis only"), "axis"}
          ]}
          no_margin
        />
        <.input
          field={@form[:action]}
          type="select"
          label={gettext("What happens")}
          options={[
            {gettext("Only record"), "observe"},
            {gettext("Warn"), "warn"},
            {gettext("Warn, then kill"), "punish"}
          ]}
          no_margin
        />
        <.input
          field={@form[:message]}
          label={gettext("Warning")}
          help_text={gettext("{area}, {seconds} and {cell} are filled in.")}
          no_margin
        />
        <.input
          field={@form[:grace_seconds]}
          type="number"
          min="0"
          max="600"
          label={gettext("Seconds to leave before the kill")}
          no_margin
        />
        <.input
          field={@form[:warning_count]}
          type="number"
          min="1"
          max="10"
          label={gettext("Warnings within that time")}
          no_margin
        />
        <.input
          field={@form[:cooldown_seconds]}
          type="number"
          min="5"
          max="600"
          label={gettext("Seconds between two kills (or warnings, when only warning)")}
          no_margin
        />
        <.input
          field={@form[:kick_after]}
          type="number"
          min="1"
          max="20"
          label={gettext("Kick after this many kills (empty: never)")}
          no_margin
        />
        <.input
          field={@form[:reset_after_seconds]}
          type="number"
          min="5"
          max="3600"
          label={gettext("Seconds out of the area that clear the record")}
          no_margin
        />
        <.input
          field={@form[:tolerance_cm]}
          type="number"
          min="0"
          max="5000"
          label={gettext("Tolerance at the edges (cm)")}
          no_margin
        />

        <fieldset class="grid gap-3 sm:col-span-2 sm:grid-cols-3">
          <legend class="mb-1 text-xs text-muted">{gettext("Never applies to")}</legend>
          <.input
            name="fence[exemptions][exempt_vip]"
            type="checkbox"
            value={exemption(@form, :exempt_vip)}
            label={gettext("VIPs")}
            no_margin
          />
          <.input
            name="fence[exemptions][exempt_flags]"
            value={Enum.join(exemption(@form, :exempt_flags) || [], ", ")}
            label={gettext("Players with these flags")}
            no_margin
          />
          <.input
            name="fence[exemptions][exempt_player_ids]"
            value={Enum.join(exemption(@form, :exempt_player_ids) || [], ", ")}
            label={gettext("These player ids")}
            no_margin
          />
        </fieldset>

        <div class="flex justify-end gap-2 sm:col-span-2">
          <.button type="button" variant="outline" phx-click="cancel" label={gettext("Cancel")} />
          <.button type="submit" color="primary" label={gettext("Save")} />
        </div>
      </.form>
    </section>
    """
  end

  defp exemption(form, key) do
    case Ecto.Changeset.get_field(form.source, :exemptions) do
      %Exemptions{} = exemptions -> Map.get(exemptions, key)
      _none -> nil
    end
  end

  # What the watcher reads and sends with the server's key. Unknown until the
  # key's permissions were checked once.
  @needed ~w(can_view_detailed_players can_view_gamestate can_message_players can_punish_players can_kick_players)

  defp missing_permissions(%{known_permissions: known}) when is_list(known),
    do: Enum.reject(@needed, &(&1 in known))

  defp missing_permissions(_server), do: []

  # ── Text ───────────────────────────────────────────────────────────────────

  defp status_text(nil),
    do: gettext("Not running: the server is off or the engine is disabled on this node.")

  defp status_text(%{state: :starting}), do: gettext("Starting.")
  defp status_text(%{state: :idle}), do: gettext("No area is on: positions are not being read.")

  defp status_text(%{state: :error, error: error}),
    do: gettext("Could not read the server: %{error}", error: error)

  defp status_text(%{state: :watching, known_layer?: false} = status),
    do:
      gettext("The map %{layer} has no geometry: the areas cannot apply on it.",
        layer: status.layer
      )

  defp status_text(%{state: :watching} = status),
    do:
      gettext(
        "%{active} area(s) on, on %{layer}. %{players} players with a position; %{inside} in a forbidden area now.",
        active: status.active,
        layer: status.layer,
        players: status.players,
        inside: status.inside
      )

  defp status_text(_status), do: ""

  defp activation_text(%Fence{enabled: false}, _now), do: gettext("Disabled")
  defp activation_text(%Fence{activation: "always"}, _now), do: gettext("Always on")

  defp activation_text(%Fence{} = fence, now) do
    if Fence.active?(fence, now),
      do:
        gettext("On by a rule until %{time} UTC",
          time: Calendar.strftime(fence.active_until, "%H:%M")
        ),
      else: gettext("Waits for a rule")
  end

  defp action_text(%Fence{action: "observe"}), do: gettext("only records")

  defp action_text(%Fence{action: "warn", cooldown_seconds: s}),
    do: gettext("warns every %{seconds}s", seconds: s)

  defp action_text(%Fence{action: "punish", grace_seconds: 0}), do: gettext("kills at once")

  defp action_text(%Fence{action: "punish", grace_seconds: s}),
    do: gettext("warns, kills after %{seconds}s", seconds: s)

  defp teams_text("allies"), do: gettext("allies")
  defp teams_text("axis"), do: gettext("axis")
  defp teams_text(_both), do: gettext("both sides")

  defp kind_text("entered"), do: gettext("Entered")
  defp kind_text("warned"), do: gettext("Warned")
  defp kind_text("punished"), do: gettext("Killed")
  defp kind_text("kicked"), do: gettext("Kicked")
  defp kind_text("failed"), do: gettext("Failed")
  defp kind_text("activated"), do: gettext("Turned on")
  defp kind_text("deactivated"), do: gettext("Turned off")
  defp kind_text(other), do: other

  defp kind_tone(kind) when kind in ~w(punished kicked failed), do: "text-error"
  defp kind_tone("warned"), do: "text-warning"
  defp kind_tone(_kind), do: nil
end
