defmodule HllConditionalActionsWeb.GeofenceLive.Index do
  @moduledoc """
  One server's map areas (`HllConditionalActions.Geofences`), under
  `/servers/:server_id/geofences`, so the header's server switch scopes it
  like every other server page.

    * `:index` - the areas as sentences (who must keep out of what, where,
      what happens, which rule turns them on), the map the server is playing
      now with the players live, who stands in a forbidden area, and what the
      areas did or would have done.
    * `:new` / `:edit` - the editor on a page of its own: the map with the
      drawing tools on the left, the area in three steps on the right.

  The map opens on the layer the server is on, read from CRCON; any other
  layer can be picked. Sectors carry the number each side gives them, or,
  while editing an area for one side, that side's numbers.
  """

  use HllConditionalActionsWeb, :live_view

  on_mount {HllConditionalActionsWeb.UserAuth, {:ensure_permission, :view_rules}}

  alias HllConditionalActions.Accounts
  alias HllConditionalActions.Discord
  alias HllConditionalActions.Games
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
  alias HllConditionalActionsWeb.GeofenceLive.Text

  import HllConditionalActionsWeb.GeofenceLive.MapCanvas, only: [map_canvas: 1]
  import HllConditionalActionsWeb.CommunityComponents, only: [pill_button: 1]

  @events 100
  @heat_days 14
  @tools ~w(cell ninth sector rect)
  @live_ms 3_000

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    user = socket.assigns.current_user

    case Enum.find(Servers.list_servers_for(user), &(to_string(&1.id) == params["server_id"])) do
      nil ->
        {:ok, push_navigate(socket, to: ~p"/geofences")}

      server ->
        if connected?(socket) do
          Geofences.subscribe(server.id)
          send(self(), :poll_live)
        end

        {:ok,
         socket
         |> assign(:page_title, gettext("Map areas"))
         |> assign(:server, server)
         |> assign(:base, ~p"/servers/#{server.id}/geofences")
         |> assign(:can_manage?, Accounts.can?(user, :manage_rules))
         |> assign(:maps, map_options())
         |> assign(selected: nil, settings_open?: false, heat?: false, heat: [], heat_map: nil)
         |> assign(:roles, role_options(server))
         |> assign(:webhooks, Discord.webhook_options())
         |> assign(editing: nil, form: nil, simple?: true, key_touched?: true)
         |> assign(zone: nil, fence_params: %{}, json_text: "", tool: "cell")
         |> assign(:show_players?, Geofences.show_players?())
         |> assign(live?: connected?(socket), follow_live?: true, polling?: false, live: nil)
         |> load()
         |> then(&assign(&1, preview_layer: known_layer(&1.assigns.status), layer_note: nil))
         |> stream(:events, Geofences.list_events(server.id, limit: @events))}
    end
  end

  @impl Phoenix.LiveView
  def handle_params(params, _url, socket),
    do: {:noreply, apply_action(socket, socket.assigns.live_action, params)}

  defp apply_action(socket, :index, _params) do
    assign(socket, editing: nil, form: nil, page_title: gettext("Map areas"))
  end

  defp apply_action(socket, :new, _params) do
    if socket.assigns.can_manage? do
      fence = %Fence{
        server_id: socket.assigns.server.id,
        teams: "axis",
        action: "punish",
        grace_seconds: 20,
        warning_count: 3,
        message: gettext("Leave {area}: you have {seconds} s."),
        exemptions: %Exemptions{},
        boundary: %{
          "id" => "area",
          "game_modes" => ["warfare"],
          "zones" => [%{"id" => "area", "mode" => "deny", "sectors" => [5]}]
        }
      }

      socket
      |> assign(:page_title, gettext("New map area"))
      |> assign(:key_touched?, false)
      |> edit(fence)
    else
      push_patch(socket, to: socket.assigns.base)
    end
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    with true <- socket.assigns.can_manage?,
         %Fence{} = fence <- Geofences.get_fence(socket.assigns.server.id, id) do
      socket
      |> assign(:page_title, fence.name)
      |> assign(:key_touched?, true)
      |> edit(fence)
    else
      _other ->
        socket
        |> put_flash(:error, gettext("That map area is gone."))
        |> push_patch(to: socket.assigns.base)
    end
  end

  defp load(socket) do
    server = socket.assigns.server
    settings = Geofences.get_settings(server.id)

    socket
    |> assign(:fences, Geofences.list_fences(server.id))
    |> assign(:rules_by_key, Geofences.rules_by_key(server))
    |> assign(:settings, settings)
    |> assign(:settings_form, to_form(Geofences.change_settings(settings), as: :settings))
    |> assign(:status, Geofences.status(server.id))
    |> assign(:now, DateTime.utc_now())
    |> assign_summary()
  end

  # What the areas did, or in test mode would have done, over the last day.
  defp assign_summary(socket) do
    since = DateTime.add(DateTime.utc_now(), -1, :day)
    simulated = socket.assigns.settings.dry_run

    assign(
      socket,
      :summary,
      Geofences.summary(socket.assigns.server.id, since, simulated: simulated)
    )
  end

  defp role_options(server) do
    case Games.fetch_profile(server.game) do
      {:ok, profile} -> Games.Profile.role_options(profile)
      :error -> []
    end
  end

  # ── Events ─────────────────────────────────────────────────────────────────

  @impl Phoenix.LiveView
  def handle_event("validate", %{"fence" => params} = all, socket),
    do: {:noreply, socket |> take_params(params, all["_target"]) |> rebuild(:validate)}

  def handle_event("save", %{"fence" => params}, socket) do
    if socket.assigns.can_manage? do
      socket = take_params(socket, params, nil)
      attrs = fence_attrs(socket.assigns)
      fence = socket.assigns.editing

      result =
        if fence.id,
          do: Geofences.update_fence(fence, attrs),
          else: Geofences.create_fence(socket.assigns.server.id, attrs)

      case result do
        {:ok, saved} ->
          {:noreply,
           socket
           |> put_flash(:info, gettext("Map area saved."))
           |> load()
           |> assign(:selected, saved.id)
           |> push_patch(to: socket.assigns.base)}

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

  def handle_event("template", %{"template" => template}, socket) do
    if socket.assigns.can_manage? and template in Geofences.templates() do
      case Geofences.create_from_template(
             socket.assigns.server.id,
             template,
             template_name(template)
           ) do
        {:ok, fence} ->
          {:noreply,
           socket
           |> put_flash(:info, gettext("Area created from the template. Check it and save."))
           |> load()
           |> push_patch(to: "#{socket.assigns.base}/#{fence.id}/edit")}

        {:error, _changeset} ->
          {:noreply, put_flash(socket, :error, gettext("Could not create the area."))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("heat", _params, socket) do
    {:noreply, socket |> update(:heat?, &(!&1)) |> assign(:heat_map, nil) |> load_heat()}
  end

  def handle_event("toggle_settings", _params, socket),
    do: {:noreply, update(socket, :settings_open?, &(!&1))}

  def handle_event("save_settings", %{"settings" => attrs}, socket) do
    if socket.assigns.can_manage? do
      case Geofences.save_settings(socket.assigns.settings, attrs) do
        {:ok, _settings} ->
          {:noreply,
           socket
           |> put_flash(:info, gettext("Settings saved."))
           |> assign(:settings_open?, false)
           |> load()}

        {:error, changeset} ->
          {:noreply, assign(socket, :settings_form, to_form(changeset, as: :settings))}
      end
    else
      {:noreply, socket}
    end
  end

  # Picking an area in the list outlines it on the map, and shows a map it
  # applies on when the one shown is not.
  def handle_event("select", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.fences, &(to_string(&1.id) == id)) do
      nil ->
        {:noreply, socket}

      fence ->
        selected = if socket.assigns.selected == fence.id, do: nil, else: fence.id
        zone = zone_from_boundary(fence.boundary)

        socket =
          if selected && preview_layer(socket.assigns) &&
               !fits?(zone, preview_layer(socket.assigns)),
             do:
               assign(
                 socket,
                 :preview_layer,
                 first_layer(List.first(zone.maps), zone.game_mode).id
               ),
             else: socket

        {:noreply, socket |> assign(:selected, selected) |> load_heat()}
    end
  end

  # ── The map ──

  def handle_event("preview", %{"preview" => %{"layer" => layer}}, socket) do
    if Maps.layer(:hll, layer),
      do:
        {:noreply,
         socket
         |> assign(preview_layer: layer, follow_live?: false, layer_note: nil)
         |> load_heat()},
      else: {:noreply, socket}
  end

  def handle_event("follow_live", _params, socket) do
    case current_layer(socket.assigns) do
      nil -> {:noreply, socket}
      layer -> {:noreply, assign(socket, preview_layer: layer, layer_note: nil)}
    end
  end

  def handle_event("tool", %{"tool" => tool}, socket) when tool in @tools,
    do: {:noreply, assign(socket, :tool, tool)}

  def handle_event("live", _params, socket) do
    live? = !socket.assigns.live?
    if live? and connected?(socket), do: send(self(), :poll_live)
    {:noreply, assign(socket, :live?, live?)}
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

  def handle_event("remove_sector", %{"sector" => sector}, socket) do
    {:noreply,
     socket
     |> update_zone(&%{&1 | sectors: List.delete(&1.sectors, sector)})
     |> rebuild(:validate)}
  end

  @impl Phoenix.LiveView
  def handle_info({:geofence_event, event}, socket),
    do: {:noreply, stream_insert(socket, :events, event, at: 0, limit: @events)}

  def handle_info({:geofence_status, server_id, status}, socket) do
    if socket.assigns.server.id == server_id,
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
      ) do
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

    {:noreply, socket |> assign(live: live, polling?: false) |> follow(live) |> load_heat()}
  end

  # The first read decides the map shown: the server's, unless the area being
  # edited does not apply there. When nothing could be read, a map is still
  # shown, and the page says why it is that one.
  defp follow(%{assigns: %{follow_live?: false}} = socket, _live), do: socket

  defp follow(socket, %{layer: layer}) when is_binary(layer) do
    layer = Maps.layer(:hll, layer)
    zone = socket.assigns.zone

    cond do
      is_nil(layer) ->
        socket |> fallback(:unknown_layer) |> assign(:follow_live?, false)

      socket.assigns.editing && !fits?(zone, layer) ->
        assign(socket, :follow_live?, false)

      true ->
        assign(socket, preview_layer: layer.id, follow_live?: false, layer_note: nil)
    end
  end

  defp follow(socket, _live), do: socket |> fallback(:read_failed) |> assign(:follow_live?, false)

  defp fallback(%{assigns: %{preview_layer: nil}} = socket, note),
    do: assign(socket, preview_layer: fallback_layer(socket.assigns), layer_note: note)

  defp fallback(socket, _note), do: socket

  defp fallback_layer(%{zone: %{} = zone}),
    do: first_layer(List.first(zone.maps), zone.game_mode).id

  defp fallback_layer(_assigns), do: first_layer(nil, "warfare").id

  defp read_live(server) do
    with {:ok, game} <- Live.game(server),
         {:ok, players} <- Live.players(server) do
      %{layer: game.layer, game: game, players: Enum.filter(players, &Live.placed?/1), error: nil}
    else
      {:error, error} -> %{layer: nil, game: nil, players: [], error: error}
    end
  end

  # What the server says right now - the score, the player count - for the
  # areas that follow them: the page's own reading, or the watcher's.
  defp game_now(assigns) do
    (assigns[:live] && assigns.live[:game]) || (assigns[:status] && assigns.status[:game])
  end

  # Where players entered the areas on the map shown, over the events kept.
  defp load_heat(%{assigns: %{heat?: true}} = socket) do
    case preview_layer(socket.assigns) do
      %{map: map} when map != socket.assigns.heat_map ->
        since = DateTime.add(DateTime.utc_now(), -@heat_days, :day)

        assign(socket,
          heat: Geofences.entry_points(socket.assigns.server.id, map, since),
          heat_map: map
        )

      _same_or_none ->
        socket
    end
  end

  defp load_heat(socket), do: socket

  # ── Form ───────────────────────────────────────────────────────────────────

  defp edit(socket, fence) do
    zone = zone_from_boundary(fence.boundary)

    socket
    |> assign(:editing, fence)
    |> assign(:fence_params, %{})
    |> assign(:zone, zone)
    |> assign(:tool, "sector")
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

  defp take_params(socket, params, target) do
    # A new area's name in rules follows its name while it is typed, until
    # the name in rules is edited itself.
    touched? = socket.assigns.key_touched? or target == ["fence", "key"]
    follow? = not touched? and (target != nil or params["key"] in [nil, ""])

    params =
      if follow?,
        do: Map.put(params, "key", Geofences.key_from_name(params["name"] || "")),
        else: params

    socket =
      assign(socket,
        fence_params: Map.drop(params, ["zone", "boundary_json"]),
        key_touched?: touched?
      )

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
      sectors:
        if(Map.has_key?(params, "sectors"),
          do: params["sectors"] |> List.wrap() |> Enum.reject(&(&1 == "")),
          else: zone.sectors
        ),
      cells: params["cells"] || zone.cells,
      rects: decode_rects(params["rects"], zone.rects),
      maps: params |> Map.get("maps", []) |> List.wrap() |> Enum.reject(&(&1 == "")),
      game_mode: params["game_mode"] || zone.game_mode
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

  defp fits?(nil, _layer), do: true

  defp fits?(zone, layer) do
    (zone.maps == [] or layer.map in zone.maps) and
      (zone.game_mode == "" or layer.mode == zone.game_mode)
  end

  # The map follows the maps and game mode the area is limited to.
  defp follow_scope(%{assigns: %{zone: zone}} = socket) do
    case preview_layer(socket.assigns) do
      nil ->
        if zone.maps == [],
          do: socket,
          else: assign(socket, :preview_layer, first_layer(hd(zone.maps), zone.game_mode).id)

      layer ->
        if fits?(zone, layer),
          do: socket,
          else:
            assign(
              socket,
              :preview_layer,
              first_layer(List.first(zone.maps) || layer.map, zone.game_mode).id
            )
    end
  end

  defp first_layer(map, mode) do
    candidates =
      Enum.filter(
        Maps.layers(:hll),
        &((is_nil(map) or &1.map == map) and (mode in [nil, ""] or &1.mode == mode))
      )
      |> Enum.sort_by(&{&1.map_name, &1.id})

    Enum.find(candidates, &(&1.id == "#{&1.map}_warfare")) || List.first(candidates) ||
      hd(Maps.layers(:hll))
  end

  # ── Map clicks ──

  defp map_editable?(assigns) do
    assigns.can_manage? and assigns.editing != nil and assigns.simple? and
      preview_layer(assigns) != nil
  end

  defp click(zone, assigns, point) do
    layer = preview_layer(assigns)
    point = {point |> elem(0) |> num(), point |> elem(1) |> num()}

    case assigns.tool do
      "cell" -> toggle_cell(zone, layer, point, false)
      "ninth" -> toggle_cell(zone, layer, point, true)
      "sector" -> toggle_sector(zone, layer, sector_team(assigns), point)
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

  # Sectors count from the home of the side the area is for; an area for
  # both sides counts each side's from its own home, so a click is read as
  # the Allies' number.
  defp sector_team(assigns) do
    case editing_teams(assigns) do
      "axis" -> :axis
      _other -> :allies
    end
  end

  defp editing_teams(%{form: %{source: changeset}}),
    do: Ecto.Changeset.get_field(changeset, :teams) || "both"

  defp editing_teams(_assigns), do: "both"

  defp canvas_team(assigns) do
    case editing_teams(assigns) do
      "axis" -> :axis
      "allies" -> :allies
      _both -> :both
    end
  end

  # ── What the map shows ──

  defp preview_layer(%{preview_layer: nil}), do: nil
  defp preview_layer(assigns), do: Maps.layer(:hll, assigns.preview_layer)

  defp known_layer(%{layer: id}) when is_binary(id), do: if(Maps.layer(:hll, id), do: id)
  defp known_layer(_status), do: nil

  # The layer the server is playing, as last read.
  defp current_layer(assigns) do
    case assigns.live do
      %{layer: layer} when is_binary(layer) -> if Maps.layer(:hll, layer), do: layer
      _other -> known_layer(assigns.status)
    end
  end

  # The areas drawn: while editing, the one being edited and, faded, the
  # other areas that are on; otherwise every area that is on, the picked one
  # outlined. Players are checked against the ones not faded.
  defp drawn_areas(%{editing: %Fence{} = editing} = assigns) do
    others =
      for fence <- assigns.fences,
          fence.id != editing.id,
          Fence.active?(fence, assigns.now, game_now(assigns)),
          boundary = Fence.boundary(fence),
          do: area(fence, boundary, :muted)

    case edited_boundary(assigns) do
      {:ok, boundary} ->
        changeset = assigns.form.source

        [
          %{
            name: Ecto.Changeset.get_field(changeset, :name) || "",
            boundary: boundary,
            teams: Ecto.Changeset.get_field(changeset, :teams),
            roles: Ecto.Changeset.get_field(changeset, :roles) || [],
            tolerance: Ecto.Changeset.get_field(changeset, :tolerance_cm) || 0,
            style: :selected
          }
          | others
        ]

      _other ->
        others
    end
  end

  defp drawn_areas(assigns) do
    for fence <- assigns.fences,
        Fence.active?(fence, assigns.now, game_now(assigns)) or fence.id == assigns.selected,
        boundary = Fence.boundary(fence),
        do: area(fence, boundary, if(fence.id == assigns.selected, do: :selected, else: :normal))
  end

  defp area(fence, boundary, style),
    do: %{
      name: fence.name,
      boundary: boundary,
      teams: fence.teams,
      roles: fence.roles || [],
      tolerance: fence.tolerance_cm,
      style: style
    }

  defp edited_boundary(assigns) do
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

    if boundary, do: Boundary.cast(boundary), else: :error
  end

  defp preview_cells(cells), do: cells |> split() |> Enum.filter(&Grid.valid?/1) |> Enum.join(",")

  defp sides("allies"), do: [:allies]
  defp sides("axis"), do: [:axis]
  defp sides(_both), do: [:allies, :axis]

  defp map_view(assigns) do
    case preview_layer(assigns) do
      nil -> nil
      layer -> map_view(assigns, layer)
    end
  end

  defp map_view(assigns, layer) do
    drawn = drawn_areas(assigns)

    resolved =
      for area <- drawn,
          team <- sides(area.teams),
          do: {area, Geofence.resolve(area.boundary, layer, team)}

    zones =
      for {area, {:ok, r}} <- resolved, zone <- r.zones, uniq: true do
        %{mode: zone.mode, rects: zone.rects, style: area.style}
      end

    reasons =
      for {area, {:unavailable, reason}} <- resolved, area.style != :muted, uniq: true, do: reason

    current = current_layer(assigns)
    players = players_on(assigns, drawn, layer)

    %{
      layer: layer,
      zones: zones,
      reasons: reasons,
      players: players,
      # The ones drawn: `players` is read either way, for who is in an area.
      drawn_players: if(assigns.show_players?, do: players, else: []),
      heat: if(assigns[:heat?], do: assigns.heat, else: []),
      current?: current == layer.id,
      current: current && Maps.layer(:hll, current),
      drawn?: drawn != []
    }
  end

  # The players read, on the map the server is on.
  defp players_on(%{live?: true, live: %{layer: id, players: players}}, drawn, %{id: id} = layer) do
    checks = checks(drawn, layer)
    Enum.map(players, &mark(&1, checks))
  end

  defp players_on(_assigns, _drawn, _layer), do: []

  # Each side's resolved areas, for the sides each area covers.
  defp checks(drawn, layer) do
    for team <- [:allies, :axis], into: %{} do
      resolved =
        for area <- drawn,
            area.style != :muted,
            team in sides(area.teams),
            {:ok, resolved} <- [Geofence.resolve(area.boundary, layer, team)],
            do: {area.name, resolved, area.tolerance, area.roles}

      {team, resolved}
    end
  end

  defp mark(player, checks) do
    breaking =
      Enum.find_value(Map.get(checks, player.team, []), fn {name, resolved, tolerance, roles} ->
        state = Geofence.evaluate(resolved, player.position, tolerance_cm: tolerance).state
        if state == :prohibited and (roles == [] or player[:role] in roles), do: name
      end)

    player
    |> Map.put(:prohibited?, breaking != nil)
    |> Map.put(:area, breaking)
  end

  defp layer_options do
    Maps.layers(:hll)
    |> Enum.group_by(& &1.map_name)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {name, layers} ->
      {name,
       layers
       |> Enum.sort_by(& &1.id)
       |> Enum.map(&{Text.layer(&1), &1.id})}
    end)
  end

  defp map_options do
    Maps.layers(:hll)
    |> Enum.uniq_by(& &1.map)
    |> Enum.map(&{&1.map_name, &1.map})
    |> Enum.sort()
  end

  defp reason_text(:not_this_layer),
    do: gettext("The area does not apply on this map or mode.")

  defp reason_text(:sector_out_of_range),
    do: gettext("The area uses a sector this map does not have.")

  defp reason_text(_reason), do: gettext("The area cannot be drawn on this map.")

  # ── Render ─────────────────────────────────────────────────────────────────

  @impl Phoenix.LiveView
  def render(%{live_action: action} = assigns) when action in [:new, :edit] do
    assigns = assign(assigns, :view, map_view(assigns))

    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      current_path={@current_path}
      nav={assigns[:nav]}
      page_title={@page_title}
      crumb={gettext("Map areas · %{server}", server: @server.name)}
      back={@base}
      back_label={gettext("Back to the map areas")}
    >
      <:actions>
        <.pill_button patch={@base}>{gettext("Cancel")}</.pill_button>
        <.pill_button id="geofence-save" type="submit" form="geofence-form" primary>
          {gettext("Save area")}
        </.pill_button>
      </:actions>

      <div
        id="geofence-editor"
        class="grid items-start gap-4 lg:grid-cols-[minmax(0,1fr)_minmax(0,28rem)] xl:grid-cols-[minmax(0,1fr)_minmax(0,34rem)]"
      >
        <section
          id="geofence-editor-map"
          class="flex flex-col gap-3 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
        >
          <div class="flex flex-wrap items-center gap-2">
            <div
              :if={@simple?}
              class="flex flex-wrap gap-1 rounded-full bg-secondary p-1"
              role="group"
              aria-label={gettext("Drawing tool")}
            >
              <button
                :for={{tool, label} <- tools()}
                id={"geofence-editor-map-tool-#{tool}"}
                type="button"
                phx-click="tool"
                phx-value-tool={tool}
                aria-pressed={to_string(tool == @tool)}
                class={[
                  "rounded-full px-3.5 py-1.5 text-xs transition-colors",
                  if(tool == @tool,
                    do: "bg-base-content font-semibold text-base-100",
                    else: "text-subtle hover:text-base-content"
                  )
                ]}
              >
                {label}
              </button>
            </div>
            <span class="flex-1"></span>
            <.layer_picker id="geofence-editor-map" view={@view} />
          </div>
          <p class="text-[0.8125rem] text-subtle">
            {if @simple?,
              do: tool_hint(@tool, editing_teams(assigns)),
              else: gettext("The map shows the JSON; edit it on the right.")}
          </p>

          <.map_body
            id="geofence-editor-map"
            view={@view}
            team={canvas_team(assigns)}
            tool={map_editable?(assigns) && @tool}
            note={@layer_note}
          />
          <.legend live?={@live? and @show_players?} />
          <p :for={reason <- (@view && @view.reasons) || []} class="text-sm text-warning">
            {reason_text(reason)}
          </p>
        </section>

        <.fence_form
          form={@form}
          simple?={@simple?}
          maps={@maps}
          zone={@zone}
          boundary_json={@json_text}
          layer={@view && @view.layer}
          rules={rules_for(@rules_by_key, @form)}
          server={@server}
          settings={@settings}
          new?={is_nil(@editing.id)}
          roles={@roles}
        />
      </div>
    </Layouts.app>
    """
  end

  def render(assigns) do
    assigns =
      assign(assigns,
        view: map_view(assigns),
        game: game_now(assigns),
        heat_days: @heat_days,
        missing: missing_permissions(assigns.server)
      )

    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      current_path={@current_path}
      nav={assigns[:nav]}
      page_title={@page_title}
      page_subtitle={gettext("Parts of the map a side must keep out of, or stay inside")}
    >
      <:actions>
        <.pill_button
          id="geofence-live-map"
          navigate={~p"/servers/#{@server.id}/live-map"}
          icon="hero-map"
        >
          {gettext("Live map")}
        </.pill_button>
        <.pill_button
          id="geofence-replay"
          navigate={~p"/servers/#{@server.id}/replay"}
          icon="hero-play"
        >
          {gettext("Replay")}
        </.pill_button>
        <.pill_button
          :if={@can_manage?}
          id="geofence-new"
          patch={"#{@base}/new"}
          primary
          icon="hero-plus"
        >
          {gettext("New area")}
        </.pill_button>
      </:actions>

      <div class="flex flex-col gap-4">
        <.status_strip
          server={@server}
          settings={@settings}
          view={@view}
          fences={@fences}
          now={@now}
          live={@live}
          game={@game}
          can_manage?={@can_manage?}
        />

        <section
          :if={@settings_open? and @can_manage?}
          id="geofence-settings"
          class="rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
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
            <.input
              field={@settings_form[:webhook_id]}
              type="select"
              prompt={gettext("Nobody")}
              options={@webhooks}
              label={gettext("Tell Discord of kills, kicks and bans")}
              no_margin
            />
            <.input
              field={@settings_form[:notify_simulated]}
              type="checkbox"
              label={gettext("Also the ones of test mode")}
              no_margin
            />
            <.input
              field={@settings_form[:track_always]}
              type="checkbox"
              label={gettext("Keep reading positions with no area on (live map, trails)")}
              no_margin
            />
            <.input
              field={@settings_form[:record_replay]}
              type="checkbox"
              label={gettext("Record the matches to replay them on the map (kept 7 days)")}
              no_margin
            />
            <.button type="submit" variant="outline" label={gettext("Save")} />
          </.form>
        </section>

        <p
          :if={@missing != []}
          id="geofence-missing-permissions"
          class="rounded-2xl bg-warning/13 px-4 py-3 text-sm text-warning"
        >
          {gettext("The server's CRCON key lacks what the areas need: %{permissions}.",
            permissions: Enum.join(@missing, ", ")
          )}
        </p>

        <div class="grid items-start gap-4 lg:grid-cols-[minmax(0,25rem)_minmax(0,1fr)]">
          <div class="flex min-w-0 flex-col gap-4">
            <section
              id="geofence-list"
              class="flex flex-col gap-2.5 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
            >
              <header class="flex items-baseline gap-2">
                <h2 class="flex-1 font-display text-xl font-semibold">
                  {gettext("Areas of this server")}
                </h2>
                <span class="text-xs text-muted">
                  {ngettext("%{count} area", "%{count} areas", length(@fences))}
                </span>
              </header>

              <p :if={@fences == []} class="text-sm text-subtle">
                {gettext(
                  "No area yet. A common first one: the enemy's last sector, turned on by a rule while the server is seeding."
                )}
              </p>

              <details
                :if={@can_manage?}
                id="geofence-templates"
                class="group rounded-2xl border border-dashed border-base-300"
                data-keep-attrs="open"
                open={@fences == []}
              >
                <summary class="flex cursor-pointer list-none items-center gap-2 px-3 py-2.5 text-[0.8125rem] font-semibold [&::-webkit-details-marker]:hidden">
                  <.icon name="hero-sparkles" class="size-4 text-accent" />
                  <span class="flex-1">{gettext("Ready-made areas")}</span>
                  <.icon
                    name="hero-chevron-down"
                    class="size-4 text-muted transition-transform group-open:rotate-180"
                  />
                </summary>
                <div class="flex flex-col gap-1.5 border-t border-base-300 p-2">
                  <button
                    :for={template <- Geofences.templates()}
                    id={"geofence-template-#{template}"}
                    type="button"
                    phx-click="template"
                    phx-value-template={template}
                    class="flex flex-col items-start gap-0.5 rounded-xl px-2.5 py-2 text-left hover:bg-secondary"
                  >
                    <span class="text-[0.8125rem] font-semibold">{template_name(template)}</span>
                    <span class="text-xs text-muted">{template_text(template)}</span>
                  </button>
                  <p class="px-2.5 pb-1 text-xs text-muted">
                    {gettext(
                      "It opens in the editor to check before it is used; copy it to the other servers on Map areas."
                    )}
                  </p>
                </div>
              </details>

              <.area_card
                :for={fence <- @fences}
                fence={fence}
                now={@now}
                game={@game}
                selected?={fence.id == @selected}
                rules={Map.get(@rules_by_key, fence.key, [])}
                layer={@view && @view.layer}
                can_manage?={@can_manage?}
                base={@base}
                server={@server}
              />
            </section>

            <.summary_card summary={@summary} dry_run={@settings.dry_run} />

            <section
              id="geofence-events"
              class="flex flex-col gap-2 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
            >
              <header class="flex flex-col gap-0.5">
                <h2 class="font-display text-lg font-semibold">{gettext("What happened")}</h2>
                <p class="text-xs text-muted">
                  {gettext("Live. In test mode, what would have reached the game is marked \"test\".")}
                </p>
              </header>
              <ol
                id="geofence-event-rows"
                phx-update="stream"
                class="flex max-h-[26rem] flex-col overflow-y-auto"
              >
                <li id="geofence-events-empty" class="hidden py-2 text-sm text-subtle only:block">
                  {gettext("Nothing yet.")}
                </li>
                <li
                  :for={{dom_id, event} <- @streams.events}
                  id={dom_id}
                  class="grid grid-cols-[4.25rem_minmax(0,1fr)_auto] items-center gap-2.5 border-t border-base-300 py-2 text-[0.8125rem] first:border-t-0"
                  title={event.detail}
                >
                  <.local_time
                    id={"#{dom_id}-at"}
                    at={event.inserted_at}
                    format="time"
                    class="font-mono text-xs text-muted"
                  />
                  <span class="truncate">
                    <strong :if={event.player_name} class="font-semibold">{event.player_name}</strong>
                    <span class={kind_tone(event.kind)}>{kind_text(event.kind)}</span>
                    <span :if={@show_players? && event.cell} class="font-mono text-xs text-subtle">· {event.cell}</span>
                    <span class="text-muted">· {event.geofence_name}</span>
                  </span>
                  <span
                    :if={event.simulated and event.kind in ~w(warned punished kicked banned)}
                    class="rounded-full bg-accent/13 px-2 py-0.5 text-[0.6875rem] font-semibold text-accent"
                  >
                    {gettext("test")}
                  </span>
                </li>
              </ol>
            </section>
          </div>

          <section
            id="geofence-map"
            class="grid gap-4 rounded-[1.75rem] bg-base-100 p-4 sm:p-5 2xl:grid-cols-[minmax(0,1fr)_14rem]"
          >
            <div class="flex min-w-0 flex-col gap-3">
              <div class="flex flex-wrap items-center gap-2">
                <.layer_picker id="geofence-map" view={@view} />
                <span class="flex-1"></span>
                <label
                  :if={@show_players?}
                  class="flex items-center gap-2 text-[0.8125rem] text-subtle"
                >
                  <input
                    id="geofence-map-live"
                    type="checkbox"
                    checked={@live?}
                    phx-click="live"
                    class="size-4 accent-[var(--color-primary)]"
                  />
                  {gettext("Players live")}
                </label>
                <label class="flex items-center gap-2 text-[0.8125rem] text-subtle">
                  <input
                    id="geofence-map-heat"
                    type="checkbox"
                    checked={@heat?}
                    phx-click="heat"
                    class="size-4 accent-[var(--color-primary)]"
                  />
                  {gettext("Where they entered (%{days} days)", days: @heat_days)}
                </label>
              </div>
              <.map_body id="geofence-map" view={@view} team={:both} tool={nil} note={@layer_note} />
              <.legend live?={@live? and @show_players?} />
              <p :if={!@show_players?} id="geofence-map-hidden" class="text-xs text-muted">
                {Text.players_hidden()}
              </p>
              <p :if={@view && !@view.drawn?} class="text-sm text-subtle">
                {gettext("No area is on right now.")}
              </p>
            </div>

            <.offenders
              view={@view}
              live?={@live?}
              live={@live}
              settings={@settings}
              show_players?={@show_players?}
            />
          </section>
        </div>
      </div>
    </Layouts.app>
    """
  end

  # ── Pieces ─────────────────────────────────────────────────────────────────

  attr :server, :map, required: true
  attr :settings, :any, required: true
  attr :view, :map, default: nil
  attr :fences, :list, required: true
  attr :now, :any, required: true
  attr :live, :map, default: nil
  attr :game, :map, default: nil
  attr :can_manage?, :boolean, required: true

  defp status_strip(assigns) do
    assigns =
      assign(assigns,
        active: Enum.count(assigns.fences, &Fence.active?(&1, assigns.now, assigns.game)),
        players: assigns.view && length(assigns.view.players),
        inside: assigns.view && Enum.count(assigns.view.players, & &1.prohibited?),
        current: assigns.view && assigns.view.current
      )

    ~H"""
    <section
      id="geofence-status"
      class="flex flex-wrap items-center gap-x-5 gap-y-3 rounded-[1.375rem] bg-base-100 px-4 py-3"
    >
      <.pill :if={@settings.dry_run} id="geofence-test-mode" tone="simulating">
        {gettext("Test mode · nothing reaches the game")}
      </.pill>
      <.pill :if={!@settings.dry_run} id="geofence-live-mode" tone="error">
        {gettext("Live · warnings and kills reach the game")}
      </.pill>
      <span class="text-sm text-subtle">
        <%= if @current do %>
          {gettext("Now on %{server}:", server: @server.name)}
          <strong class="font-semibold text-base-content">{Text.layer(@current)}</strong>
        <% else %>
          {gettext("Reading what %{server} is playing...", server: @server.name)}
        <% end %>
      </span>
      <span class="flex-1"></span>
      <span class="flex items-baseline gap-1.5">
        <strong class="font-display text-xl font-semibold">{@active}</strong>
        <span class="text-[0.8125rem] text-muted">{ngettext("area on", "areas on", @active)}</span>
      </span>
      <span :if={@players} class="flex items-baseline gap-1.5">
        <strong class="font-display text-xl font-semibold">{@players}</strong>
        <span class="text-[0.8125rem] text-muted">{gettext("players read")}</span>
      </span>
      <span :if={@inside} class="flex items-baseline gap-1.5">
        <strong class={["font-display text-xl font-semibold", @inside > 0 && "text-warning"]}>
          {@inside}
        </strong>
        <span class="text-[0.8125rem] text-muted">{gettext("in a forbidden area")}</span>
      </span>
      <button
        :if={@can_manage?}
        id="geofence-settings-toggle"
        type="button"
        phx-click="toggle_settings"
        class="flex size-10 items-center justify-center rounded-full bg-secondary text-subtle hover:text-base-content"
        aria-label={gettext("Module settings")}
      >
        <.icon name="hero-cog-6-tooth" class="size-[1.125rem]" />
      </button>
    </section>
    """
  end

  attr :fence, :map, required: true
  attr :now, :any, required: true
  attr :game, :map, default: nil
  attr :selected?, :boolean, default: false
  attr :rules, :list, default: []
  attr :layer, :any, default: nil
  attr :can_manage?, :boolean, default: false
  attr :base, :string, required: true
  attr :server, :map, required: true

  defp area_card(assigns) do
    fence = assigns.fence
    zone = zone_from_boundary(fence.boundary)

    assigns =
      assign(assigns,
        on?: Fence.active?(fence, assigns.now, assigns.game),
        mode: zone.mode,
        here?: is_nil(assigns.layer) or fits?(zone, assigns.layer)
      )

    ~H"""
    <article
      id={"fence-#{@fence.id}"}
      class={[
        "flex flex-col gap-1.5 rounded-[1.125rem] border p-3",
        cond do
          @selected? -> "border-primary/60 bg-secondary"
          @on? -> "border-base-300 bg-secondary"
          true -> "border-dashed border-base-300"
        end
      ]}
    >
      <div class="flex items-center gap-2">
        <span
          aria-hidden="true"
          class={[
            "size-3 shrink-0 rounded-[3px] border-[1.5px]",
            if(@mode == "allow", do: "border-allies bg-allies/25", else: "border-error bg-error/30")
          ]}
        ></span>
        <button
          type="button"
          phx-click="select"
          phx-value-id={@fence.id}
          aria-pressed={to_string(@selected?)}
          class={[
            "min-w-0 flex-1 truncate text-left text-[0.9375rem] font-semibold",
            !@on? && "text-subtle"
          ]}
        >
          {@fence.name}
        </button>
        <.area_state fence={@fence} on?={@on?} here?={@here?} rules={@rules} />
      </div>
      <p class={["text-[0.8125rem] leading-snug", if(@on?, do: "text-subtle", else: "text-muted")]}>
        {Text.rule(@fence)} · {Text.scope(@fence)} · {Text.action(@fence)}
        <span :if={Fence.conditional?(@fence)}>· {Text.activation(@fence)}</span>
        <span :if={Text.spawn_inside(@fence.spawn_inside)}>· {Text.spawn_inside(@fence.spawn_inside)}</span>
        <span :if={@fence.repeat_days}>· {repeat_text(@fence)}</span>
      </p>
      <p
        :if={@fence.activation == "rules" and @rules != []}
        class="flex flex-wrap items-center gap-x-1.5 gap-y-1 text-xs text-muted"
      >
        <.icon name="hero-bolt" class="size-3.5 text-accent" />
        {ngettext("Turned on by the rule", "Turned on by the rules", length(@rules))}
        <span :for={rule <- @rules} class="inline-flex items-center gap-1">
          <.link navigate={~p"/rules/#{rule.id}"} class="text-accent hover:underline">{rule.name}</.link>
          <span :if={rule_state_tone(rule) != "success"} class="text-muted">({rule_state_label(rule)})</span>
        </span>
      </p>
      <p
        :if={@fence.activation == "rules" and @fence.enabled and @rules == []}
        class="text-xs text-warning"
      >
        {gettext("Waits for a rule, but no rule of this server turns it on.")}
        <.link
          :if={@can_manage?}
          navigate={~p"/rules/new?#{[server_id: @server.id]}"}
          class="font-semibold hover:underline"
        >
          {gettext("Create one")}
        </.link>
      </p>
      <div :if={@can_manage?} class="flex flex-wrap gap-x-3 gap-y-1 pt-0.5 text-xs">
        <.link patch={"#{@base}/#{@fence.id}/edit"} class="font-semibold text-primary hover:underline">
          {gettext("Edit")}
        </.link>
        <button
          :if={@fence.activation == "rules" and @fence.enabled and not @on?}
          type="button"
          phx-click="turn_on"
          phx-value-key={@fence.key}
          class="text-subtle hover:text-base-content"
        >
          {gettext("Turn on for 30 min")}
        </button>
        <button
          :if={@fence.activation == "rules" and @on?}
          type="button"
          phx-click="turn_off"
          phx-value-key={@fence.key}
          class="text-subtle hover:text-base-content"
        >
          {gettext("Turn off")}
        </button>
        <button
          type="button"
          phx-click="toggle"
          phx-value-id={@fence.id}
          class="text-subtle hover:text-base-content"
        >
          {if @fence.enabled, do: gettext("Disable"), else: gettext("Enable")}
        </button>
        <button
          type="button"
          phx-click="delete"
          phx-value-id={@fence.id}
          data-confirm={gettext("Delete this area? Its events stay.")}
          class="text-error/80 hover:text-error"
        >
          {gettext("Delete")}
        </button>
      </div>
    </article>
    """
  end

  attr :fence, :map, required: true
  attr :on?, :boolean, required: true
  attr :here?, :boolean, required: true
  attr :rules, :list, required: true

  defp area_state(assigns) do
    ~H"""
    <%= cond do %>
      <% !@fence.enabled -> %>
        <.pill tone="neutral" dot={false} class="h-6 px-2.5 text-[0.6875rem]">
          {gettext("Disabled")}
        </.pill>
      <% !@here? -> %>
        <.pill tone="neutral" dot={false} class="h-6 px-2.5 text-[0.6875rem]">
          {gettext("Not on this map")}
        </.pill>
      <% @fence.activation == "always" -> %>
        <.pill tone="live" class="h-6 px-2.5 text-[0.6875rem]">{gettext("Always on")}</.pill>
      <% Fence.conditional?(@fence) and @on? -> %>
        <.pill tone="live" class="h-6 px-2.5 text-[0.6875rem]">{gettext("On now")}</.pill>
      <% Fence.conditional?(@fence) -> %>
        <.pill tone="neutral" dot={false} class="h-6 px-2.5 text-[0.6875rem]">
          {if @fence.activation == "score",
            do: gettext("Waits for the score"),
            else: gettext("Waits for the player count")}
        </.pill>
      <% @on? -> %>
        <.pill tone="live" class="h-6 px-2.5 text-[0.6875rem]">
          {gettext("On until")}
          <.local_time id={"fence-#{@fence.id}-until"} at={@fence.active_until} format="time" />
        </.pill>
      <% @rules == [] -> %>
        <.pill tone="warning" dot={false} class="h-6 px-2.5 text-[0.6875rem]">
          {gettext("No rule turns it on")}
        </.pill>
      <% true -> %>
        <.pill tone="neutral" dot={false} class="h-6 px-2.5 text-[0.6875rem]">
          {gettext("Waits for a rule")}
        </.pill>
    <% end %>
    """
  end

  attr :id, :string, required: true
  attr :view, :map, default: nil

  defp layer_picker(assigns) do
    ~H"""
    <form id={"#{@id}-controls"} phx-change="preview" class="flex flex-wrap items-center gap-2">
      <label class="sr-only" for={"#{@id}-layer"}>{gettext("Map and mode")}</label>
      <select
        id={"#{@id}-layer"}
        name="preview[layer]"
        class="h-10 rounded-full border border-base-300 bg-secondary px-4 text-[0.8125rem] font-semibold"
      >
        <option :if={is_nil(@view)} value="">{gettext("Reading the current map...")}</option>
        {Phoenix.HTML.Form.options_for_select(layer_options(), @view && @view.layer.id)}
      </select>
      <.pill :if={@view && @view.current?} id={"#{@id}-current"} tone="live" class="h-7">
        {gettext("the server's map now")}
      </.pill>
      <button
        :if={@view && @view.current && !@view.current?}
        id={"#{@id}-follow"}
        type="button"
        phx-click="follow_live"
        class="text-[0.8125rem] text-primary hover:underline"
      >
        {gettext("Show %{layer}, the map now", layer: Text.layer(@view.current))}
      </button>
    </form>
    """
  end

  attr :id, :string, required: true
  attr :view, :map, default: nil
  attr :team, :atom, required: true
  attr :tool, :any, default: nil
  attr :note, :atom, default: nil

  defp map_body(assigns) do
    ~H"""
    <p :if={@note} id={"#{@id}-note"} class="text-[0.8125rem] text-warning">
      {layer_note(@note)}
    </p>
    <%= if @view do %>
      <.map_canvas
        id={"#{@id}-canvas"}
        layer={@view.layer}
        team={@team}
        zones={@view.zones}
        players={@view.drawn_players}
        heat={@view[:heat] || []}
        tool={@tool}
      />
    <% else %>
      <div
        id={"#{@id}-loading"}
        class="flex aspect-square w-full items-center justify-center rounded-2xl bg-secondary text-sm text-subtle"
      >
        {gettext("Reading the map the server is on...")}
      </div>
    <% end %>
    """
  end

  defp layer_note(:read_failed),
    do: gettext("Could not read the server's map; pick the one to show.")

  defp layer_note(:unknown_layer),
    do: gettext("The server is on a map without geometry; pick the one to show.")

  defp layer_note(_note), do: ""

  attr :summary, :map, required: true
  attr :dry_run, :boolean, required: true

  defp summary_card(assigns) do
    counts = assigns.summary.counts
    assigns = assign(assigns, count: &Map.get(counts, &1, 0))

    ~H"""
    <section
      id="geofence-summary"
      class="flex flex-col gap-2.5 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
    >
      <header class="flex flex-col gap-0.5">
        <h2 class="font-display text-lg font-semibold">
          {if @dry_run,
            do: gettext("Had it been live, in the last 24 h"),
            else: gettext("In the last 24 h")}
        </h2>
        <p :if={@dry_run} class="text-xs text-muted">
          {gettext("What test mode recorded, to decide whether to turn it off.")}
        </p>
      </header>
      <div class="grid grid-cols-3 gap-2 sm:grid-cols-6">
        <div
          :for={
            {kind, label} <- [
              {"entered", gettext("entries")},
              {"warned", gettext("warnings")},
              {"punished", gettext("kills")},
              {"kicked", gettext("kicks")},
              {"banned", gettext("bans")}
            ]
          }
          data-summary={kind}
          class="flex flex-col rounded-xl bg-secondary px-2.5 py-2"
        >
          <strong class="font-display text-lg font-semibold tabular-nums">{@count.(kind)}</strong>
          <span class="text-[0.6875rem] text-muted">{label}</span>
        </div>
        <div data-summary="players" class="flex flex-col rounded-xl bg-secondary px-2.5 py-2">
          <strong class="font-display text-lg font-semibold tabular-nums">{@summary.players}</strong>
          <span class="text-[0.6875rem] text-muted">{gettext("players")}</span>
        </div>
      </div>
      <div :if={@summary.top != []} class="flex flex-col gap-1">
        <span class="text-xs text-muted">{gettext("Who entered most")}</span>
        <.link
          :for={row <- @summary.top}
          navigate={~p"/players/#{row.player_id}"}
          class="flex items-center gap-2 text-[0.8125rem] hover:underline"
        >
          <span class="min-w-0 flex-1 truncate font-semibold">{row.name || row.player_id}</span>
          <span class="tabular-nums text-subtle">
            {ngettext("%{count} entry", "%{count} entries", row.entries)}
          </span>
        </.link>
      </div>
    </section>
    """
  end

  attr :live?, :boolean, required: true

  defp legend(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-subtle">
      <span class="inline-flex items-center gap-1.5">
        <span class="size-3 rounded-[3px] border-[1.5px] border-error bg-error/30"></span>{gettext(
          "Keep out"
        )}
      </span>
      <span class="inline-flex items-center gap-1.5">
        <span class="size-3 rounded-[3px] border-[1.5px] border-allies bg-allies/25"></span>{gettext(
          "Stay inside"
        )}
      </span>
      <span class="inline-flex items-center gap-1.5">
        <span class="inline-flex size-4 items-center justify-center rounded-full border border-allies text-[0.5625rem] font-bold text-allies">1</span>
        <span class="inline-flex size-4 items-center justify-center rounded-full border border-axis text-[0.5625rem] font-bold text-axis">5</span>
        {gettext("Sector, counted by the Allies and the Axis")}
      </span>
      <span :if={@live?} class="inline-flex items-center gap-1.5">
        <span class="size-2.5 rounded-full bg-allies"></span>{gettext("Allies")}
      </span>
      <span :if={@live?} class="inline-flex items-center gap-1.5">
        <span class="size-2.5 rounded-full bg-axis"></span>{gettext("Axis")}
      </span>
      <span :if={@live?} class="inline-flex items-center gap-1.5">
        <span class="size-2.5 rounded-full border-2 border-warning"></span>{gettext(
          "In a forbidden area"
        )}
      </span>
    </div>
    """
  end

  attr :view, :map, default: nil
  attr :live?, :boolean, required: true
  attr :live, :map, default: nil
  attr :settings, :any, required: true
  attr :show_players?, :boolean, required: true

  defp offenders(assigns) do
    assigns =
      assign(assigns,
        inside:
          if(assigns.view, do: Enum.filter(assigns.view.players, & &1.prohibited?), else: []),
        seconds: div(@live_ms, 1_000)
      )

    ~H"""
    <div id="geofence-map-live-status" class="flex min-w-0 flex-col gap-2.5">
      <h2 class="font-display text-lg font-semibold">{gettext("In a forbidden area now")}</h2>
      <%= cond do %>
        <% not @live? -> %>
          <p class="text-[0.8125rem] text-subtle">{gettext("Turn on the players to see who.")}</p>
        <% is_nil(@live) -> %>
          <p class="text-[0.8125rem] text-subtle">{gettext("Reading the players...")}</p>
        <% @live.error -> %>
          <p class="text-[0.8125rem] text-error">
            {gettext("Could not read the server: %{error}", error: @live.error)}
          </p>
        <% @view && !@view.current? -> %>
          <p class="text-[0.8125rem] text-subtle">
            {gettext("The players show on the map the server is on.")}
          </p>
        <% @inside == [] -> %>
          <p class="text-[0.8125rem] text-subtle">
            {ngettext(
              "Nobody, among %{count} player on the map.",
              "Nobody, among %{count} players on the map.",
              length(@view.players)
            )}
          </p>
        <% true -> %>
          <article
            :for={player <- @inside}
            data-offender={player.name}
            class="flex flex-col gap-1 rounded-2xl bg-secondary p-3"
          >
            <strong class={[
              "truncate text-sm font-semibold",
              if(player.team == :allies, do: "text-allies", else: "text-axis")
            ]}>
              {player.name}
            </strong>
            <span class="text-xs text-subtle">
              <span :if={@show_players?}>
                <span class="font-mono">{Grid.cell_at(@view.layer, player.position)}</span> ·
              </span>
              {player.area}
            </span>
          </article>
      <% end %>
      <span class="flex-1"></span>
      <p class="text-xs text-muted">
        {gettext(
          "Read from CRCON every %{seconds} s while this page is open. Players on the spawn screen do not count.",
          seconds: @seconds
        )}
      </p>
    </div>
    """
  end

  attr :form, :any, required: true
  attr :simple?, :boolean, required: true
  attr :maps, :list, required: true
  attr :zone, :map, required: true
  attr :boundary_json, :string, required: true
  attr :layer, :any, required: true
  attr :rules, :list, required: true
  attr :server, :map, required: true
  attr :settings, :any, required: true
  attr :new?, :boolean, required: true
  attr :roles, :list, default: []

  defp fence_form(assigns) do
    changeset = assigns.form.source

    assigns =
      assign(assigns,
        teams: Ecto.Changeset.get_field(changeset, :teams) || "both",
        activation: Ecto.Changeset.get_field(changeset, :activation) || "rules",
        action: Ecto.Changeset.get_field(changeset, :action) || "warn",
        key: Ecto.Changeset.get_field(changeset, :key),
        picked_roles: Ecto.Changeset.get_field(changeset, :roles) || [],
        spawn_inside: Ecto.Changeset.get_field(changeset, :spawn_inside) || "same"
      )

    ~H"""
    <section
      id="geofence-form-card"
      class="flex flex-col gap-4 rounded-[1.75rem] bg-base-100 p-4 sm:p-5"
    >
      <.form
        for={@form}
        id="geofence-form"
        phx-change="validate"
        phx-submit="save"
        class="flex flex-col gap-4"
      >
        <div class="grid gap-3 sm:grid-cols-[minmax(0,1fr)_13rem]">
          <.input field={@form[:name]} label={gettext("Name")} no_margin />
          <.input
            field={@form[:key]}
            label={gettext("Name in rules")}
            class="pc-text-input font-mono text-xs"
            no_margin
          />
        </div>

        <.step number={1} title={gettext("Where and who")}>
          <div :if={@simple?} class="flex flex-wrap gap-x-4 gap-y-3">
            <div class="flex flex-col gap-1.5">
              <span class="text-xs text-muted">{gettext("The area")}</span>
              <.segmented
                name="fence[zone][mode]"
                label={gettext("The area")}
                value={@zone.mode}
                options={[{gettext("Keep out"), "deny"}, {gettext("Stay inside"), "allow"}]}
              />
            </div>
            <div class="flex flex-col gap-1.5">
              <span class="text-xs text-muted">{gettext("For")}</span>
              <.segmented
                name="fence[teams]"
                label={gettext("For")}
                value={@teams}
                options={team_options()}
              />
            </div>
          </div>
          <div :if={!@simple?} class="flex flex-col gap-1.5">
            <span class="text-xs text-muted">{gettext("For")}</span>
            <.segmented
              name="fence[teams]"
              label={gettext("For")}
              value={@teams}
              options={team_options()}
            />
          </div>

          <details id="geofence-roles" class="group relative" data-keep-attrs="open">
            <summary class="flex cursor-pointer list-none flex-col gap-1.5 [&::-webkit-details-marker]:hidden">
              <span class="pc-label">{gettext("Roles")}</span>
              <span class="flex h-11 items-center rounded-xl border border-base-300 bg-base-100 px-3 text-sm">
                <span class="flex-1 truncate">
                  {if @picked_roles == [],
                    do: gettext("Every role"),
                    else: Enum.map_join(@picked_roles, ", ", &Text.role_name/1)}
                </span>
                <.icon
                  name="hero-chevron-down"
                  class="size-4 text-muted transition-transform group-open:rotate-180"
                />
              </span>
            </summary>
            <div class="mt-1.5 grid max-h-60 grid-cols-2 gap-1 overflow-y-auto rounded-xl border border-base-300 bg-base-100 p-2">
              <input type="hidden" name="fence[roles][]" value="" />
              <label
                :for={{label, value} <- @roles}
                class="flex items-center gap-2 rounded-lg px-2 py-1 text-[0.8125rem] hover:bg-secondary"
              >
                <input
                  type="checkbox"
                  name="fence[roles][]"
                  value={value}
                  checked={value in @picked_roles}
                />
                {label}
              </label>
            </div>
            <p class="mt-1 text-xs text-muted">
              {gettext("Only these roles break the area; none ticked means everyone.")}
            </p>
          </details>

          <div :if={@simple?} id="geofence-marked" class="flex flex-wrap items-center gap-1.5">
            <span class="mr-1 text-xs text-muted">{gettext("Marked on the map")}</span>
            <span
              :if={@zone.sectors == [] and @zone.rects == [] and String.trim(@zone.cells) == ""}
              class="text-xs text-subtle"
            >
              {gettext("nothing yet: use the tools on the map")}
            </span>
            <span
              :for={sector <- @zone.sectors}
              class="inline-flex h-7 items-center gap-1 rounded-full bg-primary/12 pr-1 pl-3 text-xs font-semibold text-primary"
            >
              {sector_chip(sector, @teams)}
              <button
                type="button"
                phx-click="remove_sector"
                phx-value-sector={sector}
                class="rounded-full p-0.5 hover:bg-primary/20"
                aria-label={gettext("Remove sector %{n}", n: sector)}
              >
                <.icon name="hero-x-mark" class="size-3.5" />
              </button>
            </span>
            <span
              :for={{rect, i} <- Enum.with_index(@zone.rects)}
              class="inline-flex h-7 items-center gap-1 rounded-full bg-primary/12 pr-1 pl-3 text-xs font-semibold tabular-nums text-primary"
            >
              {rect_text(rect, @layer)}
              <button
                type="button"
                phx-click="remove_rect"
                phx-value-index={i}
                class="rounded-full p-0.5 hover:bg-primary/20"
                aria-label={gettext("Remove rectangle")}
              >
                <.icon name="hero-x-mark" class="size-3.5" />
              </button>
            </span>
            <input type="hidden" name="fence[zone][sectors][]" value="" />
            <input
              :for={sector <- @zone.sectors}
              type="hidden"
              name="fence[zone][sectors][]"
              value={sector}
            />
            <input type="hidden" name="fence[zone][rects]" value={Jason.encode!(@zone.rects)} />
          </div>
          <.input
            :if={@simple?}
            name="fence[zone][cells]"
            value={@zone.cells}
            label={gettext("Cells")}
            help_text={gettext("Clicked on the map, or typed: E5, or E5.7 for a ninth (numpad).")}
            no_margin
          />

          <div :if={@simple?} class="grid gap-3 sm:grid-cols-2">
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
            <details id="geofence-maps" class="group relative" data-keep-attrs="open">
              <summary class="flex cursor-pointer list-none flex-col gap-1.5 [&::-webkit-details-marker]:hidden">
                <span class="pc-label">{gettext("Maps")}</span>
                <span class="flex h-11 items-center rounded-xl border border-base-300 bg-base-100 px-3 text-sm">
                  <span class="flex-1 truncate">
                    {if @zone.maps == [],
                      do: gettext("All maps"),
                      else: Enum.map_join(@zone.maps, ", ", &Text.map_name/1)}
                  </span>
                  <.icon
                    name="hero-chevron-down"
                    class="size-4 text-muted transition-transform group-open:rotate-180"
                  />
                </span>
              </summary>
              <div class="mt-1.5 grid max-h-60 grid-cols-2 gap-1 overflow-y-auto rounded-xl border border-base-300 bg-base-100 p-2">
                <input type="hidden" name="fence[zone][maps][]" value="" />
                <label
                  :for={{name, id} <- @maps}
                  class="flex items-center gap-2 rounded-lg px-2 py-1 text-[0.8125rem] hover:bg-secondary"
                >
                  <input
                    type="checkbox"
                    name="fence[zone][maps][]"
                    value={id}
                    checked={id in @zone.maps}
                  />
                  {name}
                </label>
              </div>
            </details>
          </div>

          <p :if={@simple?} class="text-xs text-subtle">
            <button type="button" phx-click="as_json" class="text-primary hover:underline">
              {gettext("Edit as JSON")}
            </button>
            {gettext("for several zones.")}
          </p>

          <.input
            :if={!@simple?}
            name="fence[boundary_json]"
            type="textarea"
            rows="12"
            value={@boundary_json}
            label={gettext("Boundary (JSON)")}
            class="w-full rounded-xl border border-base-300 bg-base-100 p-3 font-mono text-xs"
            no_margin
          />
          <p :for={error <- Keyword.get_values(@form.errors, :boundary)} class="text-sm text-error">
            {translate_error(error)}
          </p>
        </.step>

        <.step number={2} title={gettext("When it applies")}>
          <div class="flex flex-col gap-2.5">
            <label class={[
              "flex cursor-pointer items-start gap-2 rounded-2xl border p-3 text-[0.8125rem]",
              if(@activation == "always",
                do: "border-primary/50 bg-primary/5 font-semibold",
                else: "border-base-300 text-subtle"
              )
            ]}>
              <input
                type="radio"
                name="fence[activation]"
                value="always"
                checked={@activation == "always"}
                class="mt-0.5"
              />
              {gettext("Always")}
            </label>
            <div class={[
              "flex flex-col gap-2 rounded-2xl border p-3",
              if(@activation == "rules",
                do: "border-primary/50 bg-primary/5",
                else: "border-base-300"
              )
            ]}>
              <label class={[
                "flex cursor-pointer items-center gap-2 text-[0.8125rem]",
                @activation == "rules" && "font-semibold"
              ]}>
                <input
                  type="radio"
                  name="fence[activation]"
                  value="rules"
                  checked={@activation == "rules"}
                />
                {gettext("While a rule keeps it on")}
              </label>
              <div :if={@activation == "rules"} id="geofence-form-rules" class="flex flex-col gap-1.5">
                <div
                  :for={rule <- @rules}
                  class="flex items-center gap-2 rounded-xl bg-base-100 px-2.5 py-2 text-[0.8125rem]"
                >
                  <.icon name="hero-bolt" class="size-3.5 shrink-0 text-accent" />
                  <.link
                    navigate={~p"/rules/#{rule.id}"}
                    class="min-w-0 flex-1 truncate font-semibold hover:underline"
                  >
                    {rule.name}
                  </.link>
                  <.rule_state rule={rule} />
                </div>
                <p :if={@rules == [] and not @new?} class="text-xs text-warning">
                  {gettext("No rule of this server turns this area on yet.")}
                </p>
                <p :if={@new?} class="text-xs text-subtle">
                  {gettext("Save the area, then make a rule turn it on by its name in rules.")}
                </p>
                <.link
                  navigate={~p"/rules/new?#{[server_id: @server.id]}"}
                  class="text-[0.8125rem] font-semibold text-primary hover:underline"
                >
                  {gettext("+ Create a rule that turns it on")}
                </.link>
              </div>
            </div>
            <div
              id="geofence-activation-score"
              class={[
                "flex flex-col gap-2 rounded-2xl border p-3",
                if(@activation == "score",
                  do: "border-primary/50 bg-primary/5",
                  else: "border-base-300"
                )
              ]}
            >
              <label class={[
                "flex cursor-pointer items-center gap-2 text-[0.8125rem]",
                @activation == "score" && "font-semibold"
              ]}>
                <input
                  type="radio"
                  name="fence[activation]"
                  value="score"
                  checked={@activation == "score"}
                />
                {gettext("While a side is far ahead on points")}
              </label>
              <p
                :if={@activation == "score"}
                class="flex flex-wrap items-center gap-x-2 gap-y-1.5 text-sm text-subtle"
              >
                {gettext("On while one side leads by")}
                <.sentence_number
                  field={@form[:min_lead]}
                  min="1"
                  max="4"
                  label={gettext("Points ahead")}
                />
                {gettext("points or more (3 is 4-1). Off again when the gap closes.")}
              </p>
            </div>
            <div
              id="geofence-activation-players"
              class={[
                "flex flex-col gap-2 rounded-2xl border p-3",
                if(@activation == "players",
                  do: "border-primary/50 bg-primary/5",
                  else: "border-base-300"
                )
              ]}
            >
              <label class={[
                "flex cursor-pointer items-center gap-2 text-[0.8125rem]",
                @activation == "players" && "font-semibold"
              ]}>
                <input
                  type="radio"
                  name="fence[activation]"
                  value="players"
                  checked={@activation == "players"}
                />
                {gettext("While the server is seeding")}
              </label>
              <p
                :if={@activation == "players"}
                class="flex flex-wrap items-center gap-x-2 gap-y-1.5 text-sm text-subtle"
              >
                {gettext("On while there are fewer than")}
                <.sentence_number
                  field={@form[:max_players]}
                  min="2"
                  max="100"
                  label={gettext("Players")}
                />
                {gettext("players; off by itself once it fills.")}
              </p>
            </div>
          </div>
        </.step>

        <.step number={3} title={gettext("What happens")}>
          <.segmented
            name="fence[action]"
            label={gettext("What happens")}
            value={@action}
            options={[
              {gettext("Only record"), "observe"},
              {gettext("Warn"), "warn"},
              {gettext("Warn, then kill"), "punish"}
            ]}
          />
          <p
            :if={@action == "punish"}
            class="flex flex-wrap items-center gap-x-2 gap-y-1.5 text-sm text-subtle"
          >
            {gettext("Warn")}
            <.sentence_number
              field={@form[:warning_count]}
              min="1"
              max="10"
              label={gettext("Warnings")}
            />
            {gettext("times within")}
            <.sentence_number
              field={@form[:grace_seconds]}
              min="0"
              max="600"
              label={gettext("Seconds to leave")}
            />
            {gettext("s; if they stay, kill.")}
          </p>
          <p
            :if={@action == "warn"}
            class="flex flex-wrap items-center gap-x-2 gap-y-1.5 text-sm text-subtle"
          >
            {gettext("Warn every")}
            <.sentence_number
              field={@form[:cooldown_seconds]}
              min="5"
              max="600"
              label={gettext("Seconds between warnings")}
            />
            {gettext("s while they stay.")}
          </p>
          <.input
            :if={@action != "observe"}
            field={@form[:message]}
            label={gettext("Warning the player sees")}
            help_text={gettext("{area}, {seconds} and {cell} are filled in.")}
            no_margin
          />
          <div :if={@action != "observe"} class="flex flex-col gap-1.5">
            <span class="text-xs text-muted">
              {gettext("Who spawns inside (a garrison left there)")}
            </span>
            <.segmented
              name="fence[spawn_inside]"
              label={gettext("Who spawns inside")}
              value={@spawn_inside}
              options={[
                {gettext("Like anyone"), "same"},
                {gettext("Full time again"), "grace"},
                {gettext("Only warn"), "warn"}
              ]}
            />
          </div>
        </.step>

        <details
          id="geofence-more"
          class="group rounded-2xl border border-base-300"
          data-keep-attrs="open"
        >
          <summary class="flex cursor-pointer list-none items-center gap-3 px-4 py-3 [&::-webkit-details-marker]:hidden">
            <span class="flex flex-1 flex-col gap-0.5">
              <span class="text-[0.8125rem] font-semibold">{gettext("More options")}</span>
              <span class="text-xs text-muted">
                {gettext(
                  "Time between kills, kick, repeat offenders, edge tolerance and who is exempt"
                )}
              </span>
            </span>
            <.icon
              name="hero-chevron-down"
              class="size-4 text-muted transition-transform group-open:rotate-180"
            />
          </summary>
          <div class="grid gap-3 border-t border-base-300 p-4 sm:grid-cols-2">
            <.input
              :if={@action == "punish"}
              field={@form[:cooldown_seconds]}
              type="number"
              min="5"
              max="600"
              label={gettext("Seconds between two kills")}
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
            <fieldset
              :if={@action == "punish"}
              id="geofence-repeat"
              class="grid gap-3 sm:col-span-2 sm:grid-cols-4"
            >
              <legend class="mb-1 text-xs text-muted">
                {gettext("Repeat offenders: counting the times a player broke this server's areas")}
              </legend>
              <.input
                field={@form[:repeat_days]}
                type="number"
                min="1"
                max="14"
                label={gettext("Over the last days (empty: off)")}
                no_margin
              />
              <.input
                field={@form[:repeat_kick_at]}
                type="number"
                min="2"
                max="50"
                label={gettext("Kick instead of kill from time")}
                no_margin
              />
              <.input
                field={@form[:repeat_ban_at]}
                type="number"
                min="2"
                max="50"
                label={gettext("Ban from time")}
                no_margin
              />
              <.input
                field={@form[:ban_hours]}
                type="number"
                min="1"
                max="720"
                label={gettext("Ban hours")}
                no_margin
              />
            </fieldset>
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
          </div>
        </details>

        <p
          :if={@settings.dry_run}
          class="flex items-center gap-2 rounded-2xl bg-accent/13 px-3.5 py-2.5 text-xs text-accent"
        >
          <span class="size-[7px] shrink-0 rounded-full border-[1.5px] border-dashed border-current"></span>
          {gettext("%{server} is in test mode: warnings and kills only go to the log.",
            server: @server.name
          )}
        </p>
      </.form>
    </section>
    """
  end

  attr :number, :integer, required: true
  attr :title, :string, required: true
  slot :inner_block, required: true

  defp step(assigns) do
    ~H"""
    <fieldset class="flex flex-col gap-3 border-t border-base-300 pt-4">
      <legend class="contents">
        <span class="flex items-center gap-2.5">
          <span class="flex size-6 items-center justify-center rounded-full bg-secondary font-mono text-xs text-subtle">
            {@number}
          </span>
          <span class="font-display text-[1.0625rem] font-semibold">{@title}</span>
        </span>
      </legend>
      {render_slot(@inner_block)}
    </fieldset>
    """
  end

  attr :field, Phoenix.HTML.FormField, required: true
  attr :label, :string, required: true
  attr :min, :string, default: nil
  attr :max, :string, default: nil

  defp sentence_number(assigns) do
    ~H"""
    <input
      type="number"
      id={@field.id}
      name={@field.name}
      value={@field.value}
      min={@min}
      max={@max}
      aria-label={@label}
      class="h-8 w-16 rounded-[0.625rem] border border-base-300 bg-secondary text-center text-sm text-base-content"
    />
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

  defp tool_hint("cell", _teams),
    do: gettext("Click a cell to add it to the area or take it out.")

  defp tool_hint("ninth", _teams), do: gettext("Click to add or take out one ninth of a cell.")

  defp tool_hint("sector", "allies"),
    do: gettext("Click a sector to add it or take it out. Sectors count from the Allies' home.")

  defp tool_hint("sector", "axis"),
    do: gettext("Click a sector to add it or take it out. Sectors count from the Axis' home.")

  defp tool_hint("sector", _both),
    do:
      gettext(
        "Click a sector to add it or take it out. Each side counts from its own home: a click picks the Allies' number."
      )

  defp tool_hint("rect", _teams),
    do: gettext("Drag to draw a rectangle. Click inside one to remove it.")

  defp sector_chip(sector, "both"), do: gettext("Sector %{n} of each side", n: sector)
  defp sector_chip(sector, _team), do: gettext("Sector %{n}", n: sector)

  # A drawn rectangle by the cells of its corners, on the map shown.
  defp rect_text([x0, y0, x1, y1], %{} = layer) do
    "#{Grid.cell_at(layer, {x0, y0}) || "?"} → #{Grid.cell_at(layer, {x1, y1}) || "?"}"
  end

  defp rect_text(_rect, _layer), do: gettext("rectangle")

  defp rules_for(rules_by_key, form) do
    key = form.source |> Ecto.Changeset.get_field(:key) |> to_string() |> String.downcase()
    Map.get(rules_by_key, key, [])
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

  defp kind_text(kind), do: Text.event_kind(kind)

  defp kind_tone(kind) when kind in ~w(punished kicked banned failed), do: "text-error"
  defp kind_tone("warned"), do: "text-warning"
  defp kind_tone(_kind), do: "text-subtle"

  defp team_options do
    [
      {gettext("Both"), "both"},
      {gettext("Allies"), "allies"},
      {gettext("Axis"), "axis"},
      {gettext("Who leads"), "leading"}
    ]
  end

  defp repeat_text(fence) do
    parts =
      [
        fence.repeat_kick_at &&
          gettext("kicks on offense %{n}", n: fence.repeat_kick_at),
        fence.repeat_ban_at &&
          gettext("bans %{hours} h on offense %{n}",
            n: fence.repeat_ban_at,
            hours: fence.ban_hours
          )
      ]
      |> Enum.filter(& &1)

    gettext("repeat offenders over %{days} days: %{what}",
      days: fence.repeat_days,
      what: if(parts == [], do: gettext("counted only"), else: Enum.join(parts, ", "))
    )
  end

  defp template_name("seeding_last_sector"), do: gettext("Seeding: enemy's last sector")
  defp template_name("seeding_middle"), do: gettext("Seeding: up to the middle sector")
  defp template_name("spawn_camping"), do: gettext("Spawn camping from 4-1")
  defp template_name("tanks_last_sector"), do: gettext("Tanks out of the last sector")

  defp template_text("seeding_last_sector"),
    do: gettext("Nobody enters the enemy's last sector while under 40 players.")

  defp template_text("seeding_middle"),
    do: gettext("Nobody goes past the middle sector while under 40 players.")

  defp template_text("spawn_camping"),
    do:
      gettext(
        "The side ahead by 3 or more keeps out of the enemy's last sector, where the losers spawn."
      )

  defp template_text("tanks_last_sector"),
    do: gettext("Tank crews keep out of the enemy's last sector, infantry may go.")
end
