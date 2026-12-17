defmodule HllConditionalActions.Geofence.Rect do
  @moduledoc """
  An axis-aligned rectangle in world centimetres, x to the right and y down,
  as on the in-game map. Edges belong to the rectangle.
  """

  @enforce_keys [:x_min, :y_min, :x_max, :y_max]
  defstruct [:x_min, :y_min, :x_max, :y_max]

  @type t :: %__MODULE__{x_min: float(), y_min: float(), x_max: float(), y_max: float()}
  @type point :: {number(), number()} | {number(), number(), number()}

  @doc """
  A rectangle from two corners, in any order.

      iex> alias HllConditionalActions.Geofence.Rect
      iex> Rect.new(10, 20, 0, 5)
      %Rect{x_min: 0.0, y_min: 5.0, x_max: 10.0, y_max: 20.0}
  """
  @spec new(number(), number(), number(), number()) :: t()
  def new(x1, y1, x2, y2) do
    %__MODULE__{
      x_min: min(x1, x2) / 1,
      y_min: min(y1, y2) / 1,
      x_max: max(x1, x2) / 1,
      y_max: max(y1, y2) / 1
    }
  end

  @doc "A rectangle from `[x1, y1, x2, y2]`."
  @spec from_list([number()]) :: t()
  def from_list([x1, y1, x2, y2]), do: new(x1, y1, x2, y2)

  @doc "The rectangle as `[x_min, y_min, x_max, y_max]`."
  @spec to_list(t()) :: [float()]
  def to_list(%__MODULE__{} = r), do: [r.x_min, r.y_min, r.x_max, r.y_max]

  @doc """
  Whether a point (x, y, and an ignored z) is inside or on an edge.

      iex> alias HllConditionalActions.Geofence.Rect
      iex> r = Rect.new(0, 0, 100, 100)
      iex> {Rect.contains?(r, {100, 50}), Rect.contains?(r, {50, 50, -300}), Rect.contains?(r, {101, 0})}
      {true, true, false}
  """
  @spec contains?(t(), point()) :: boolean()
  def contains?(%__MODULE__{} = r, point) do
    {x, y} = xy(point)
    x >= r.x_min and x <= r.x_max and y >= r.y_min and y <= r.y_max
  end

  @doc """
  The rectangle grown by `cm` on every side; a negative `cm` shrinks it, and a
  rectangle shrunk to nothing is `nil`.

      iex> alias HllConditionalActions.Geofence.Rect
      iex> Rect.grow(Rect.new(0, 0, 100, 100), 10)
      %Rect{x_min: -10.0, y_min: -10.0, x_max: 110.0, y_max: 110.0}
      iex> Rect.grow(Rect.new(0, 0, 100, 100), -50)
      nil
  """
  @spec grow(t(), number()) :: t() | nil
  def grow(%__MODULE__{} = r, cm) do
    grown = %__MODULE__{
      x_min: r.x_min - cm,
      y_min: r.y_min - cm,
      x_max: r.x_max + cm,
      y_max: r.y_max + cm
    }

    if grown.x_min < grown.x_max and grown.y_min < grown.y_max, do: grown
  end

  @doc """
  How far a point is from the rectangle's edge, inside or out.

      iex> alias HllConditionalActions.Geofence.Rect
      iex> r = Rect.new(0, 0, 100, 100)
      iex> {Rect.distance_to_edge(r, {30, 50}), Rect.distance_to_edge(r, {130, 140})}
      {30.0, 50.0}
  """
  @spec distance_to_edge(t(), point()) :: float()
  def distance_to_edge(%__MODULE__{} = r, point) do
    {x, y} = xy(point)

    if contains?(r, {x, y}) do
      Enum.min([x - r.x_min, r.x_max - x, y - r.y_min, r.y_max - y]) / 1
    else
      dx = max(max(r.x_min - x, 0), x - r.x_max)
      dy = max(max(r.y_min - y, 0), y - r.y_max)
      :math.sqrt(dx * dx + dy * dy)
    end
  end

  @doc "The centre of the rectangle."
  @spec center(t()) :: {float(), float()}
  def center(%__MODULE__{} = r), do: {(r.x_min + r.x_max) / 2, (r.y_min + r.y_max) / 2}

  defp xy({x, y}), do: {x, y}
  defp xy({x, y, _z}), do: {x, y}
end
