defmodule HllConditionalActions.Geofence.Boundary do
  @moduledoc """
  Where players may be: allow zones form a union, deny zones are cut out of
  it, and with no allow zone only the deny zones are off limits.

  `game_modes`, `maps` and `layers` limit where the boundary applies (empty
  means everywhere); on any other layer it is unavailable, never a
  violation. The boundary says nothing about what happens to a player who
  breaks it - that belongs to whoever enforces it.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias HllConditionalActions.Geofence.Zone

  @type t :: %__MODULE__{}

  @primary_key false
  embedded_schema do
    field :id, :string
    field :game_modes, {:array, :string}, default: []
    field :maps, {:array, :string}, default: []
    field :layers, {:array, :string}, default: []
    embeds_many :zones, Zone, on_replace: :delete
  end

  @doc "Builds a changeset for a boundary."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(boundary, attrs) do
    boundary
    |> cast(attrs, [:id, :game_modes, :maps, :layers])
    |> validate_required([:id])
    |> validate_length(:id, max: 80)
    |> update_change(:game_modes, &lower/1)
    |> update_change(:maps, &lower/1)
    |> update_change(:layers, &lower/1)
    |> cast_embed(:zones, required: true)
    |> validate_length(:zones, min: 1, max: 50)
    |> validate_unique_zone_ids()
  end

  @doc """
  A boundary from plain data (a form, a JSON file).

      iex> alias HllConditionalActions.Geofence.Boundary
      iex> {:ok, b} = Boundary.cast(%{"id" => "lastcap", "zones" => [%{"id" => "z", "sectors" => [5]}]})
      iex> {b.id, hd(b.zones).mode, hd(b.zones).sectors}
      {"lastcap", "deny", [5]}
      iex> {:error, _changeset} = Boundary.cast(%{"id" => "empty", "zones" => []})
  """
  @spec cast(map()) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def cast(attrs) when is_map(attrs) do
    %__MODULE__{} |> changeset(attrs) |> apply_action(:validate)
  end

  @doc """
  The boundary as plain data, the shape `cast/1` reads back.

      iex> alias HllConditionalActions.Geofence.Boundary
      iex> {:ok, b} = Boundary.cast(%{"id" => "e5", "zones" => [%{"id" => "z", "cells" => ["e5"]}]})
      iex> Boundary.to_map(b)
      %{"id" => "e5", "game_modes" => [], "maps" => [], "layers" => [],
        "zones" => [%{"id" => "z", "mode" => "deny", "rects" => [], "cells" => ["E5"], "sectors" => []}]}
  """
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = boundary) do
    %{
      "id" => boundary.id,
      "game_modes" => boundary.game_modes,
      "maps" => boundary.maps,
      "layers" => boundary.layers,
      "zones" =>
        for zone <- boundary.zones do
          %{
            "id" => zone.id,
            "mode" => zone.mode,
            "rects" => zone.rects,
            "cells" => zone.cells,
            "sectors" => zone.sectors
          }
        end
    }
  end

  defp lower(list), do: Enum.map(list, &(&1 |> String.trim() |> String.downcase()))

  defp validate_unique_zone_ids(changeset) do
    ids = changeset |> get_field(:zones, []) |> Enum.map(& &1.id)

    if length(ids) == length(Enum.uniq(ids)),
      do: changeset,
      else: add_error(changeset, :zones, "zone ids must be unique")
  end
end
