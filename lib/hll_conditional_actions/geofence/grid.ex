defmodule HllConditionalActions.Geofence.Grid do
  @moduledoc """
  The in-game map grid: ten columns A–J left to right, ten rows 1–10 top to
  bottom, each square split in nine like a numpad:

      7 8 9
      4 5 6
      1 2 3

  A cell is written `"E5"` (a whole square) or `"E5.7"` (its top-left ninth).
  """

  alias HllConditionalActions.Geofence.Layer
  alias HllConditionalActions.Geofence.Rect

  @columns ~w(A B C D E F G H I J)
  # Numpad key => {column, row} of the ninth inside its square.
  @numpad %{
    7 => {0, 0},
    8 => {1, 0},
    9 => {2, 0},
    4 => {0, 1},
    5 => {1, 1},
    6 => {2, 1},
    1 => {0, 2},
    2 => {1, 2},
    3 => {2, 2}
  }

  @doc """
  The rectangle of a cell on a layer.

      iex> alias HllConditionalActions.Geofence.{Grid, Maps, Rect}
      iex> kursk = Maps.layer(:hll, "kursk_warfare")
      iex> Grid.cell(kursk, "A1")
      {:ok, %Rect{x_min: -99200.0, y_min: -99200.0, x_max: -79360.0, y_max: -79360.0}}
      iex> {:ok, r} = Grid.cell(kursk, "j10.3")
      iex> Rect.to_list(r) |> Enum.map(&round/1)
      [92587, 92587, 99200, 99200]
      iex> Grid.cell(kursk, "K1")
      {:error, :invalid_cell}
  """
  @spec cell(Layer.t(), String.t()) :: {:ok, Rect.t()} | {:error, :invalid_cell}
  def cell(%Layer{} = layer, cell) when is_binary(cell) do
    case parse(cell) do
      {:ok, column, row, pad} -> {:ok, rect(layer, column, row, pad)}
      :error -> {:error, :invalid_cell}
    end
  end

  def cell(_layer, _cell), do: {:error, :invalid_cell}

  @doc """
  Whether a cell is written correctly.

      iex> alias HllConditionalActions.Geofence.Grid
      iex> {Grid.valid?("E5"), Grid.valid?("e5.9"), Grid.valid?("E11"), Grid.valid?("E5.0")}
      {true, true, false, false}
  """
  @spec valid?(String.t()) :: boolean()
  def valid?(cell), do: is_binary(cell) and parse(cell) != :error

  @doc """
  The cell a point is in, with its numpad, or `nil` off the map.

      iex> alias HllConditionalActions.Geofence.{Grid, Maps}
      iex> kursk = Maps.layer(:hll, "kursk_warfare")
      iex> Grid.cell_at(kursk, {-26712.39, -4842.25, 9949.0})
      "D5.2"
      iex> Grid.cell_at(kursk, {0, 120_000})
      nil
  """
  @spec cell_at(Layer.t(), Rect.point()) :: String.t() | nil
  def cell_at(%Layer{side_cm: side} = layer, point) do
    {x, y} = xy(point)
    square = side / 10

    if Rect.contains?(Layer.map_rect(layer), {x, y}) do
      gx = min((x + side / 2) / square, 9.999999)
      gy = min((y + side / 2) / square, 9.999999)
      column = trunc(gx)
      row = trunc(gy)
      sub = {trunc((gx - column) * 3), trunc((gy - row) * 3)}
      {pad, _} = Enum.find(@numpad, fn {_pad, at} -> at == sub end)
      "#{Enum.at(@columns, column)}#{row + 1}.#{pad}"
    end
  end

  defp parse(cell) do
    case Regex.run(~r/^\s*([A-Ja-j])(10|[1-9])(?:\.([1-9]))?\s*$/, cell) do
      [_, column, row] ->
        {:ok, column_index(column), String.to_integer(row) - 1, nil}

      [_, column, row, pad] ->
        {:ok, column_index(column), String.to_integer(row) - 1, String.to_integer(pad)}

      nil ->
        :error
    end
  end

  defp column_index(letter), do: Enum.find_index(@columns, &(&1 == String.upcase(letter)))

  defp rect(%Layer{side_cm: side}, column, row, nil) do
    square = side / 10
    x = -side / 2 + column * square
    y = -side / 2 + row * square
    Rect.new(x, y, x + square, y + square)
  end

  defp rect(layer, column, row, pad) do
    %Rect{x_min: x, y_min: y} = rect(layer, column, row, nil)
    ninth = layer.side_cm / 30
    {sx, sy} = @numpad[pad]
    Rect.new(x + sx * ninth, y + sy * ninth, x + (sx + 1) * ninth, y + (sy + 1) * ninth)
  end

  defp xy({x, y}), do: {x, y}
  defp xy({x, y, _z}), do: {x, y}
end
