defmodule HllConditionalActionsWeb.GeofenceLive.All do
  @moduledoc """
  The map areas of every server, at `/geofences`: each server with the map
  it is on and whether its areas only record or act, then the areas as rows
  and the servers as columns, so an area missing on a server shows - and can
  be copied there.

  Each server keeps its own areas; rules turn them on by the name in rules,
  so an area with the same name on several servers is turned on by the same
  rule on each. With one server the page is that server's.
  """

  use HllConditionalActionsWeb, :live_view

  on_mount {HllConditionalActionsWeb.UserAuth, {:ensure_permission, :view_rules}}

  alias HllConditionalActions.Accounts
  alias HllConditionalActions.Features
  alias HllConditionalActions.Geofence.Maps
  alias HllConditionalActions.Geofences
  alias HllConditionalActions.Geofences.Fence
  alias HllConditionalActions.Servers
  alias HllConditionalActionsWeb.GeofenceLive.Text

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    user = socket.assigns.current_user
    visible = Servers.list_servers_for(user)
    installed = Features.installed_by_server(Enum.map(visible, & &1.id))
    servers = Enum.filter(visible, &(:geofence in Map.get(installed, &1.id, MapSet.new())))

    case {servers, Enum.find(servers, &(to_string(&1.id) == params["server"]))} do
      {_servers, %{} = server} ->
        {:ok, push_navigate(socket, to: ~p"/servers/#{server.id}/geofences")}

      {[server], nil} ->
        {:ok, push_navigate(socket, to: ~p"/servers/#{server.id}/geofences")}

      {servers, nil} ->
        if connected?(socket), do: Enum.each(servers, &Geofences.subscribe(&1.id))

        {:ok,
         socket
         |> assign(:page_title, gettext("Map areas"))
         |> assign(:servers, servers)
         |> assign(:can_manage?, Accounts.can?(user, :manage_rules))
         |> load()}
    end
  end

  defp load(socket) do
    servers = socket.assigns.servers
    fences = Geofences.list_fences_for_servers(Enum.map(servers, & &1.id))

    rows =
      fences
      |> Enum.group_by(& &1.key)
      |> Enum.map(fn {key, list} ->
        %{key: key, sample: hd(list), by_server: Map.new(list, &{&1.server_id, &1})}
      end)
      |> Enum.sort_by(&String.downcase(&1.sample.name))

    socket
    |> assign(:rows, rows)
    |> assign(:now, DateTime.utc_now())
    |> assign(:info, Map.new(servers, &{&1.id, server_info(&1, fences)}))
  end

  defp server_info(server, fences) do
    status = Geofences.status(server.id)
    now = DateTime.utc_now()

    %{
      settings: Geofences.get_settings(server.id),
      layer:
        with(
          %{layer: id} when is_binary(id) <- status,
          do: Maps.layer(:hll, id),
          else: (_ -> nil)
        ),
      active: Enum.count(fences, &(&1.server_id == server.id and Fence.active?(&1, now))),
      rules: Geofences.rules_by_key(server)
    }
  end

  @impl Phoenix.LiveView
  def handle_event("copy", %{"key" => key, "server" => server_id}, socket) do
    with true <- socket.assigns.can_manage?,
         %{sample: fence} <- Enum.find(socket.assigns.rows, &(&1.key == key)),
         %{} = server <- Enum.find(socket.assigns.servers, &(to_string(&1.id) == server_id)) do
      case Geofences.copy_fence(fence, server.id) do
        {:ok, _copy} ->
          {:noreply,
           socket
           |> put_flash(
             :info,
             gettext("%{area} copied to %{server}.", area: fence.name, server: server.name)
           )
           |> load()}

        {:error, _changeset} ->
          {:noreply, put_flash(socket, :error, gettext("Could not copy the area there."))}
      end
    else
      _other -> {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_info({:geofences_changed, _server_id}, socket), do: {:noreply, load(socket)}
  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      current_path={@current_path}
      nav={assigns[:nav]}
      page_title={@page_title}
      page_subtitle={
        gettext("Each server keeps its own areas; rules turn them on by their name in rules")
      }
    >
      <.empty_state
        :if={@servers == []}
        icon="hero-map"
        title={gettext("No server runs the map areas")}
        description={gettext("Install it from a server's Modules page.")}
      />

      <div :if={@servers != []} class="flex flex-col gap-4">
        <div id="geofence-servers" class="grid gap-3 sm:grid-cols-2 xl:grid-cols-3">
          <.link
            :for={server <- @servers}
            id={"geofence-server-#{server.id}"}
            navigate={~p"/servers/#{server.id}/geofences"}
            class="flex flex-col gap-1.5 rounded-[1.25rem] bg-base-100 p-4 transition-colors hover:bg-secondary"
          >
            <span class="font-semibold">{server.name}</span>
            <span class="text-xs text-subtle">
              {if layer = @info[server.id].layer, do: Text.layer(layer) <> " · ", else: ""}{ngettext(
                "%{count} area on",
                "%{count} areas on",
                @info[server.id].active
              )}
            </span>
            <.pill
              :if={@info[server.id].settings.dry_run}
              tone="simulating"
              class="self-start h-6 px-2.5 text-[0.6875rem]"
            >
              {gettext("Test mode")}
            </.pill>
            <.pill
              :if={!@info[server.id].settings.dry_run}
              tone="error"
              class="self-start h-6 px-2.5 text-[0.6875rem]"
            >
              {gettext("Live · punishes for real")}
            </.pill>
          </.link>
        </div>

        <section id="geofence-matrix" class="rounded-[1.75rem] bg-base-100 p-4 sm:p-5">
          <p :if={@rows == []} class="text-sm text-subtle">
            {gettext("No area on any server yet. Open a server above to make the first.")}
          </p>
          <div :if={@rows != []} class="overflow-x-auto">
            <table class="w-full min-w-[40rem] text-left text-sm">
              <thead class="text-xs text-muted">
                <tr class="border-b border-base-300">
                  <th class="py-2 pr-4 font-medium">{gettext("Area")}</th>
                  <th :for={server <- @servers} class="py-2 pr-4 font-medium">{server.name}</th>
                </tr>
              </thead>
              <tbody>
                <tr
                  :for={row <- @rows}
                  id={"geofence-row-#{row.key}"}
                  class="border-b border-base-300 last:border-0"
                >
                  <td class="py-3 pr-4 align-top">
                    <span class="flex flex-col gap-0.5">
                      <strong class="font-semibold">{row.sample.name}</strong>
                      <span class="text-xs text-muted">{Text.rule(row.sample)} · {Text.scope(
                        row.sample
                      )}</span>
                      <span class="font-mono text-[0.6875rem] text-muted">{row.key}</span>
                    </span>
                  </td>
                  <td :for={server <- @servers} class="py-3 pr-4 align-top">
                    <%= case row.by_server[server.id] do %>
                      <% nil -> %>
                        <button
                          :if={@can_manage?}
                          id={"geofence-copy-#{row.key}-#{server.id}"}
                          type="button"
                          phx-click="copy"
                          phx-value-key={row.key}
                          phx-value-server={server.id}
                          class="rounded-full border border-dashed border-base-300 px-3 py-1 text-xs text-subtle hover:text-base-content"
                        >
                          {gettext("+ Copy here")}
                        </button>
                        <span :if={!@can_manage?} class="text-xs text-muted">{gettext("missing")}</span>
                      <% fence -> %>
                        <.link
                          navigate={~p"/servers/#{server.id}/geofences"}
                          class={["text-xs", state_tone(fence, @now, @info[server.id].rules)]}
                        >
                          {state_text(fence, @now, @info[server.id].rules)}
                        </.link>
                    <% end %>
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

  defp state_text(%Fence{enabled: false}, _now, _rules), do: gettext("Disabled")
  defp state_text(%Fence{activation: "always"}, _now, _rules), do: gettext("Always on")

  defp state_text(fence, now, rules) do
    cond do
      Fence.active?(fence, now) ->
        gettext("On until %{time} UTC", time: Calendar.strftime(fence.active_until, "%H:%M"))

      Map.get(rules, fence.key, []) == [] ->
        gettext("No rule turns it on")

      true ->
        gettext("Waits for a rule")
    end
  end

  defp state_tone(%Fence{enabled: false}, _now, _rules), do: "text-muted"

  defp state_tone(fence, now, rules) do
    cond do
      Fence.active?(fence, now) -> "font-semibold text-primary"
      fence.activation == "rules" and Map.get(rules, fence.key, []) == [] -> "text-warning"
      true -> "text-subtle"
    end
  end
end
