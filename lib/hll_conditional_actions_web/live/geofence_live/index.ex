defmodule HllConditionalActionsWeb.GeofenceLive.Index do
  @moduledoc """
  Map areas (`HllConditionalActions.Geofences`): each server's areas, the
  watcher's status, test mode, and what the areas did or would have done.

  An area is edited here with simple fields - one zone of sectors and grid
  cells - or as the boundary's JSON when it is more than that. The map
  editor comes later.
  """

  use HllConditionalActionsWeb, :live_view

  on_mount {HllConditionalActionsWeb.UserAuth, {:ensure_permission, :view_rules}}

  alias HllConditionalActions.Accounts
  alias HllConditionalActions.Features
  alias HllConditionalActions.Geofence.Maps
  alias HllConditionalActions.Geofences
  alias HllConditionalActions.Geofences.Fence
  alias HllConditionalActions.Rules.Exemptions
  alias HllConditionalActions.Servers

  @events 100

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
        |> load()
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

  def handle_event("validate", %{"fence" => params}, socket) do
    changeset =
      socket.assigns.editing
      |> Geofences.change_fence(attrs(params, socket.assigns.simple?))
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :form, to_form(changeset, as: :fence))}
  end

  def handle_event("save", %{"fence" => params}, socket) do
    if socket.assigns.can_manage? do
      attrs = attrs(params, socket.assigns.simple?)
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

  def handle_event("as_json", _params, socket), do: {:noreply, assign(socket, :simple?, false)}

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

  def handle_info(_message, socket), do: {:noreply, socket}

  # ── Form ───────────────────────────────────────────────────────────────────

  defp edit(socket, fence) do
    socket
    |> assign(:editing, fence)
    |> assign(:simple?, simple?(fence.boundary))
    |> assign(:form, to_form(Geofences.change_fence(fence), as: :fence))
  end

  # One zone of sectors and cells fits the simple fields; anything else is
  # edited as JSON.
  defp simple?(%{"zones" => [zone]}), do: (zone["rects"] || []) == []
  defp simple?(_boundary), do: false

  defp attrs(params, true) do
    zone = params["zone"] || %{}

    boundary = %{
      "id" => blank_to(params["key"], "area"),
      "game_modes" => List.wrap(blank_list(zone["game_mode"])),
      "maps" => zone |> Map.get("maps", []) |> List.wrap() |> Enum.reject(&(&1 == "")),
      "zones" => [
        %{
          "id" => "area",
          "mode" => zone["mode"] || "deny",
          "sectors" => zone |> Map.get("sectors", []) |> List.wrap() |> Enum.reject(&(&1 == "")),
          "cells" => split(zone["cells"])
        }
      ]
    }

    params |> Map.drop(["zone", "boundary_json"]) |> Map.put("boundary", boundary)
  end

  defp attrs(params, false) do
    params |> Map.drop(["zone", "boundary_json"]) |> Map.put("boundary", params["boundary_json"])
  end

  defp blank_to(value, default) when value in [nil, ""], do: default
  defp blank_to(value, _default), do: value

  defp blank_list(value) when value in [nil, ""], do: []
  defp blank_list(value), do: value

  defp split(nil), do: []

  defp split(text),
    do: text |> String.split(~r/[\s,;]+/, trim: true)

  # The zone the simple fields show, from what the form holds now.
  defp zone_of(form) do
    boundary =
      case Ecto.Changeset.get_field(form.source, :boundary) do
        %{} = b -> b
        _other -> %{}
      end

    zone =
      case boundary["zones"] do
        [%{} = first | _] -> first
        _none -> %{}
      end

    %{
      mode: Map.get(zone, "mode", "deny"),
      sectors: zone |> list("sectors") |> Enum.map(&to_string/1),
      cells: zone |> list("cells") |> Enum.join(", "),
      maps: list(boundary, "maps"),
      game_mode: boundary |> list("game_modes") |> List.first("")
    }
  end

  defp list(map, key), do: Map.get(map, key) || []

  defp boundary_json(form) do
    case form.params["boundary_json"] || Ecto.Changeset.get_field(form.source, :boundary) do
      text when is_binary(text) -> text
      %{} = map -> Jason.encode!(map, pretty: true)
      _other -> ""
    end
  end

  defp map_options do
    Maps.layers(:hll)
    |> Enum.uniq_by(& &1.map)
    |> Enum.map(&{&1.map_name, &1.map})
    |> Enum.sort()
  end

  defp pick_server([], _id), do: nil
  defp pick_server(servers, id), do: Enum.find(servers, hd(servers), &(to_string(&1.id) == id))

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

        <.fence_form
          :if={@form}
          form={@form}
          simple?={@simple?}
          maps={@maps}
          zone={zone_of(@form)}
          boundary_json={boundary_json(@form)}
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
          <p class="text-xs text-subtle sm:col-span-2">
            <button type="button" phx-click="as_json" class="text-primary hover:underline">
              {gettext("Edit as JSON")}
            </button>
            {gettext("for several zones or rectangles in world coordinates.")}
          </p>
        </fieldset>

        <.input
          :if={!@simple?}
          name="fence[boundary_json]"
          type="textarea"
          rows="12"
          value={@boundary_json}
          label={gettext("Boundary (JSON)")}
          class="font-mono text-xs"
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
