defmodule HllConditionalActions.Geofences.Live do
  @moduledoc """
  What the game says right now, read from CRCON for the map areas: the layer
  being played and every player's position.

  Used by the watcher and by the map on the Map areas page.
  """

  alias HllConditionalActions.Crcon
  alias HllConditionalActions.Servers.Server

  @type player :: %{
          id: String.t(),
          name: String.t(),
          team: :allies | :axis | nil,
          position: {number(), number(), number()} | nil,
          is_vip: boolean(),
          flags: [String.t()]
        }

  @doc "The id of the layer being played, such as `kursk_warfare`."
  @spec layer(Server.t()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def layer(server) do
    case Crcon.get_gamestate(server) do
      {:ok, gamestate} -> {:ok, get_in(gamestate, ["current_map", "id"])}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  @doc "Every player on the server, with their position."
  @spec players(Server.t()) :: {:ok, [player()]} | {:error, String.t()}
  def players(server) do
    case Crcon.get_detailed_players(server) do
      {:ok, %{"players" => players}} when is_map(players) ->
        {:ok, players |> Map.values() |> Enum.map(&player/1)}

      {:ok, _other} ->
        {:ok, []}

      {:error, error} ->
        {:error, Exception.message(error)}
    end
  end

  @doc """
  Whether a player is somewhere on the map. Players on the spawn screen read
  as the origin.

      iex> alias HllConditionalActions.Geofences.Live
      iex> {Live.placed?(%{position: {10, 0, 0}}), Live.placed?(%{position: {0, 0, 5}}), Live.placed?(%{position: nil})}
      {true, false, false}
  """
  @spec placed?(map()) :: boolean()
  def placed?(%{position: {x, y, _z}}), do: x != 0 or y != 0
  def placed?(_player), do: false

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
end
