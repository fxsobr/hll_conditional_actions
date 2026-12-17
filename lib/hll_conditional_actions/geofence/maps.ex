defmodule HllConditionalActions.Geofence.Maps do
  @moduledoc """
  The geometry of every layer, read at compile time from
  `priv/geofence/<game>.json`.

  The file is exported from hllrcon (https://github.com/timraay/hllrcon, MIT)
  by `scripts/export_geofence_maps.py`; refresh it when the game adds a map.
  A game without a file has no layers, and geofences there are unavailable.
  """

  alias HllConditionalActions.Geofence.Layer
  alias HllConditionalActions.Geofence.Rect

  @root Path.expand("../../../priv/geofence", __DIR__)

  @data (for game <- ~w(hll hllv), into: %{} do
           file = Path.join(@root, "#{game}.json")
           @external_resource file

           data =
             case File.read(file) do
               {:ok, body} -> Jason.decode!(body)
               {:error, _reason} -> %{"source" => nil, "maps" => %{}, "layers" => []}
             end

           {game, data}
         end)

  @teams %{"allies" => :allies, "axis" => :axis}
  @edges %{"left" => :left, "right" => :right, "top" => :top, "bottom" => :bottom}

  @layers (for {game, data} <- @data, into: %{} do
             layers =
               for raw <- data["layers"], into: %{} do
                 map = data["maps"][raw["map"]]

                 sectors =
                   raw["sectors"]
                   |> Enum.with_index()
                   |> Enum.map(fn {sector, index} ->
                     %{
                       index: index,
                       bounds: Rect.from_list(sector["bounds"]),
                       owner: @teams[sector["owner"]],
                       objectives:
                         for o <- sector["objectives"] do
                           [x, y, z] = o["hard"]

                           %{
                             id: o["id"],
                             name: o["name"],
                             soft: Rect.from_list(o["soft"]),
                             hard: {x / 1, y / 1, z / 1},
                             radius: o["radius"] / 1
                           }
                         end
                     }
                   end)

                 layer = %Layer{
                   id: raw["id"],
                   map: raw["map"],
                   map_name: map["name"],
                   mode: raw["mode"],
                   side_cm: map["side_cm"] / 1,
                   home:
                     Map.new(raw["home"], fn {team, edge} -> {@teams[team], @edges[edge]} end),
                   sectors: sectors
                 }

                 {String.downcase(raw["id"]), layer}
               end

             {game, layers}
           end)

  @doc """
  A layer by its id, as CRCON reports it (`get_gamestate`'s
  `current_map.id`), in any case.

      iex> alias HllConditionalActions.Geofence.Maps
      iex> layer = Maps.layer(:hll, "KURSK_WARFARE")
      iex> {layer.map_name, layer.mode, layer.side_cm, length(layer.sectors)}
      {"Kursk", "warfare", 198400.0, 5}
      iex> Maps.layer(:hll, "nowhere_warfare")
      nil
  """
  @spec layer(atom() | String.t(), String.t() | nil) :: Layer.t() | nil
  def layer(game, id) when is_binary(id), do: Map.get(layers_of(game), String.downcase(id))
  def layer(_game, _id), do: nil

  @doc "Every layer of a game, sorted by id."
  @spec layers(atom() | String.t()) :: [Layer.t()]
  def layers(game), do: game |> layers_of() |> Map.values() |> Enum.sort_by(& &1.id)

  @doc "Where the game's data came from, such as `\"hllrcon 2.1.1.1\"`."
  @spec source(atom() | String.t()) :: String.t() | nil
  def source(game), do: @data[folder(game)]["source"]

  defp layers_of(game), do: Map.fetch!(@layers, folder(game))

  defp folder(game) when game in [:hllv, "hllv"], do: "hllv"
  defp folder(_game), do: "hll"
end
