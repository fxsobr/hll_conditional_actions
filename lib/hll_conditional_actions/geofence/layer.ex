defmodule HllConditionalActions.Geofence.Layer do
  @moduledoc """
  The geometry of one layer (a map in a game mode), from
  `HllConditionalActions.Geofence.Maps`.

    * `side_cm` - the side of the whole in-game map, a square centred on the
      origin with the A–J × 1–10 grid
    * `home` - the edge each side starts from (`:left`, `:right`, `:top` or
      `:bottom`)
    * `sectors` - in the game's order, each with its `bounds`, the side that
      holds it at the start (`nil` for the middle one) and its `objectives`
  """

  alias HllConditionalActions.Geofence.Rect

  @enforce_keys [:id, :map, :map_name, :mode, :side_cm, :home, :sectors]
  defstruct [:id, :map, :map_name, :mode, :side_cm, :home, :sectors]

  @type edge :: :left | :right | :top | :bottom
  @type team :: :allies | :axis
  @type objective :: %{
          id: String.t(),
          name: String.t(),
          soft: Rect.t(),
          hard: {float(), float(), float()},
          radius: float()
        }
  @type sector :: %{
          index: non_neg_integer(),
          bounds: Rect.t(),
          owner: team() | nil,
          objectives: [objective()]
        }
  @type t :: %__MODULE__{
          id: String.t(),
          map: String.t(),
          map_name: String.t(),
          mode: String.t(),
          side_cm: float(),
          home: %{team() => edge()},
          sectors: [sector()]
        }

  @doc "The whole in-game map as a rectangle."
  @spec map_rect(t()) :: Rect.t()
  def map_rect(%__MODULE__{side_cm: side}), do: Rect.new(-side / 2, -side / 2, side / 2, side / 2)
end
