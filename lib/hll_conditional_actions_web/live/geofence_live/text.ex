defmodule HllConditionalActionsWeb.GeofenceLive.Text do
  @moduledoc """
  The words the map area pages use for an area: one sentence for what it
  forbids, where it applies, what happens to who breaks it, and its state.
  """

  use Gettext, backend: HllConditionalActionsWeb.Gettext

  alias HllConditionalActions.Geofence.Layer
  alias HllConditionalActions.Geofence.Maps
  alias HllConditionalActions.Geofences.Fence

  @doc "Why the maps show no players (`Geofences.show_players?/0`)."
  @spec players_hidden() :: String.t()
  def players_hidden do
    gettext(
      "Where the players are is not shown, so that nobody passes it on during a match. The areas keep being watched. Whoever runs the app can turn it on with SHOW_PLAYERS_ON_MAP."
    )
  end

  @doc "Who must keep out or stay inside what, as one sentence."
  @spec rule(Fence.t()) :: String.t()
  def rule(%Fence{boundary: boundary, teams: teams} = fence) do
    who = who(teams) <> roles(fence.roles)

    case zones(boundary) do
      [zone] ->
        what = what(zone, teams)

        if zone["mode"] == "allow",
          do: gettext("%{who} must stay inside %{what}", who: who, what: what),
          else: gettext("%{who} must keep out of %{what}", who: who, what: what)

      zones ->
        ngettext("%{who}: %{count} zone", "%{who}: %{count} zones", length(zones), who: who)
    end
  end

  @doc "Where an area applies: its maps and game mode."
  @spec scope(Fence.t() | map()) :: String.t()
  def scope(%Fence{boundary: boundary}), do: scope(boundary || %{})

  def scope(boundary) when is_map(boundary) do
    maps = boundary |> Map.get("maps", []) |> List.wrap()
    mode = boundary |> Map.get("game_modes", []) |> List.wrap() |> List.first()

    case {maps, mode} do
      {[], nil} -> gettext("every map")
      {[], mode} -> gettext("every %{mode} map", mode: mode_label(mode))
      {maps, nil} -> map_names(maps)
      {maps, mode} -> "#{map_names(maps)} · #{mode_label(mode)}"
    end
  end

  @doc "What happens to a player who breaks the area."
  @spec action(Fence.t()) :: String.t()
  def action(%Fence{action: "observe"}), do: gettext("only records")

  def action(%Fence{action: "warn", cooldown_seconds: s}),
    do: gettext("warns every %{seconds} s", seconds: s)

  def action(%Fence{action: "punish", grace_seconds: 0}), do: gettext("kills at once")

  def action(%Fence{action: "punish", grace_seconds: s, warning_count: n}),
    do:
      ngettext(
        "warns once, kills after %{seconds} s",
        "warns %{count} times, kills after %{seconds} s",
        n || 1,
        seconds: s
      )

  def action(_fence), do: ""

  @doc "The side a map area applies to."
  @spec who(String.t() | nil) :: String.t()
  def who("allies"), do: gettext("The Allies")
  def who("axis"), do: gettext("The Axis")
  def who("leading"), do: gettext("The side ahead on points")
  def who(_both), do: gettext("Both sides")

  @doc "The roles an area applies to, after who: \" (tank crews)\"."
  @spec roles([String.t()] | nil) :: String.t()
  def roles(roles) when roles in [nil, []], do: ""

  def roles(roles) do
    if Enum.sort(roles) == ["crewman", "tankcommander"],
      do: " " <> gettext("(tank crews)"),
      else: " (" <> Enum.map_join(roles, ", ", &role_name/1) <> ")"
  end

  @doc "A role by the name the game gives it."
  @spec role_name(String.t()) :: String.t()
  def role_name(role) do
    case HllConditionalActions.Games.Profile.fetch_role(
           HllConditionalActions.Games.profile!(:hll),
           role
         ) do
      {:ok, %{label: label}} -> label
      :error -> role
    end
  end

  @doc "When an area that turns itself on does so."
  @spec activation(Fence.t()) :: String.t()
  def activation(%Fence{activation: "score", min_lead: lead}),
    do: gettext("on while a side leads by %{lead} or more", lead: lead)

  def activation(%Fence{activation: "players", max_players: n}),
    do: gettext("on while under %{count} players", count: n)

  def activation(%Fence{activation: "always"}), do: gettext("always on")
  def activation(_fence), do: gettext("on while a rule keeps it on")

  @doc "What happens to a player who spawns inside."
  @spec spawn_inside(String.t() | nil) :: String.t() | nil
  def spawn_inside("grace"), do: gettext("who spawns inside gets the full time again")
  def spawn_inside("warn"), do: gettext("who spawns inside is only warned")
  def spawn_inside(_same), do: nil

  @doc "A game mode by its name in the game."
  @spec mode_label(String.t() | nil) :: String.t()
  def mode_label("warfare"), do: gettext("Warfare")
  def mode_label("offensive"), do: gettext("Offensive")
  def mode_label("skirmish"), do: gettext("Skirmish")
  def mode_label(other), do: to_string(other)

  @doc "What an event says happened to the player."
  @spec event_kind(String.t()) :: String.t()
  def event_kind("entered"), do: gettext("entered")
  def event_kind("warned"), do: gettext("was warned")
  def event_kind("punished"), do: gettext("was killed")
  def event_kind("kicked"), do: gettext("was kicked")
  def event_kind("banned"), do: gettext("was banned")
  def event_kind("left"), do: gettext("left")
  def event_kind("failed"), do: gettext("failed")
  def event_kind("activated"), do: gettext("Turned on")
  def event_kind("deactivated"), do: gettext("Turned off")
  def event_kind(other), do: other

  @doc "A layer as the page names it, such as Carentan · Warfare."
  @spec layer(Layer.t() | nil) :: String.t()
  def layer(nil), do: ""

  def layer(%Layer{} = layer) do
    night = if String.contains?(String.downcase(layer.id), "night"), do: " · " <> gettext("night")
    "#{layer.map_name} · #{mode_label(layer.mode)}#{night}"
  end

  @doc "A map by its name, from its id."
  @spec map_name(String.t()) :: String.t()
  def map_name(map) do
    Enum.find_value(Maps.layers(:hll), map, &(&1.map == map && &1.map_name))
  end

  defp map_names(maps) when length(maps) > 2,
    do: ngettext("%{count} map", "%{count} maps", length(maps))

  defp map_names(maps), do: Enum.map_join(maps, ", ", &map_name/1)

  defp zones(%{"zones" => zones}) when is_list(zones), do: zones
  defp zones(_boundary), do: []

  defp what(zone, teams) do
    sectors = zone |> Map.get("sectors", []) |> List.wrap() |> Enum.map(&to_string/1)
    cells = zone |> Map.get("cells", []) |> List.wrap()
    rects = zone |> Map.get("rects", []) |> List.wrap()

    parts =
      [
        sectors != [] && sectors_text(sectors, teams),
        cells != [] && Enum.join(cells, ", "),
        rects != [] &&
          ngettext("%{count} drawn rectangle", "%{count} drawn rectangles", length(rects))
      ]
      |> Enum.filter(&is_binary/1)

    if parts == [], do: gettext("nothing marked yet"), else: Enum.join(parts, " + ")
  end

  defp sectors_text(sectors, "both"),
    do:
      ngettext("sector %{list} of each side", "sectors %{list} of each side", length(sectors),
        list: Enum.join(sectors, ", ")
      )

  defp sectors_text(sectors, _team),
    do:
      ngettext("their sector %{list}", "their sectors %{list}", length(sectors),
        list: Enum.join(sectors, ", ")
      )
end
