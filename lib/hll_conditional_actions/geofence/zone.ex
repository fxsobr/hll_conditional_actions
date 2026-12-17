defmodule HllConditionalActions.Geofence.Zone do
  @moduledoc """
  One part of a `HllConditionalActions.Geofence.Boundary`: an area players
  must stay in (`"allow"`) or keep out of (`"deny"`).

  The area is the union of:

    * `rects` - rectangles in world centimetres, `[x1, y1, x2, y2]`
    * `cells` - grid cells, `"E5"` or `"E5.7"` (see `HllConditionalActions.Geofence.Grid`)
    * `sectors` - sectors counted from the side's own home edge, 1 being
      the one it starts in; with five sectors, 5 is the enemy's last one
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias HllConditionalActions.Geofence.Grid

  @modes ~w(allow deny)

  @type t :: %__MODULE__{}

  @primary_key false
  embedded_schema do
    field :id, :string
    field :mode, :string, default: "deny"
    field :rects, {:array, {:array, :float}}, default: []
    field :cells, {:array, :string}, default: []
    field :sectors, {:array, :integer}, default: []
  end

  @doc "The zone modes."
  @spec modes() :: [String.t()]
  def modes, do: @modes

  @doc "Builds a changeset for a zone."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(zone, attrs) do
    zone
    |> cast(attrs, [:id, :mode, :rects, :cells, :sectors])
    |> validate_required([:id, :mode])
    |> validate_length(:id, max: 80)
    |> validate_inclusion(:mode, @modes)
    |> update_change(:cells, fn cells ->
      Enum.map(cells, &(&1 |> String.trim() |> String.upcase()))
    end)
    |> validate_change(:rects, &validate_rects/2)
    |> validate_change(:cells, &validate_cells/2)
    |> validate_change(:sectors, &validate_sectors/2)
    |> validate_not_empty()
  end

  defp validate_rects(field, rects) do
    if Enum.all?(rects, &valid_rect?/1),
      do: [],
      else: [{field, "must be lists of four coordinates with some area"}]
  end

  defp valid_rect?([x1, y1, x2, y2]), do: x1 != x2 and y1 != y2
  defp valid_rect?(_other), do: false

  defp validate_cells(field, cells) do
    case Enum.reject(cells, &Grid.valid?/1) do
      [] -> []
      bad -> [{field, "has cells off the grid: #{Enum.join(bad, ", ")}"}]
    end
  end

  defp validate_sectors(field, sectors) do
    if Enum.all?(sectors, &(&1 in 1..10)), do: [], else: [{field, "must be from 1 to 10"}]
  end

  defp validate_not_empty(changeset) do
    empty? = Enum.all?([:rects, :cells, :sectors], &(get_field(changeset, &1) in [nil, []]))

    if empty?,
      do: add_error(changeset, :rects, "draw an area, or pick cells or sectors"),
      else: changeset
  end
end
