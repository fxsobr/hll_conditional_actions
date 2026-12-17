defmodule HllConditionalActions.Geofence do
  @moduledoc """
  Geofences: areas of a map players must keep out of, or stay in.

  This module is pure geometry, with no CRCON, database or enforcement:

    1. a `HllConditionalActions.Geofence.Boundary` describes the areas, in
       world rectangles, grid cells or sectors counted from a side's home;
    2. `resolve/3` turns it into rectangles on one layer
       (`HllConditionalActions.Geofence.Maps`), for one side when it uses
       sectors;
    3. `evaluate/3` says whether a player's position (`world_position` in
       CRCON's detailed player list) is permitted.

  Positions are world centimetres, x to the right and y down, as on the
  in-game map. A result is `:permitted`, `:prohibited` or `:unavailable`;
  callers must treat `:unavailable` as "do nothing", never as a violation.
  """

  alias HllConditionalActions.Geofence.Boundary
  alias HllConditionalActions.Geofence.Grid
  alias HllConditionalActions.Geofence.Layer
  alias HllConditionalActions.Geofence.Rect

  defmodule Resolved do
    @moduledoc "A boundary turned into rectangles on one layer."
    @enforce_keys [:boundary_id, :layer_id, :zones]
    defstruct [:boundary_id, :layer_id, :team, :zones]

    @type zone :: %{id: String.t(), mode: :allow | :deny, rects: [Rect.t()]}
    @type t :: %__MODULE__{
            boundary_id: String.t(),
            layer_id: String.t(),
            team: :allies | :axis | nil,
            zones: [zone()]
          }
  end

  defmodule Evaluation do
    @moduledoc """
    Whether a position is permitted.

      * `reason` - `:denied_zone`, `:outside_allowed_zones`,
        `:invalid_position`, or why the boundary could not be resolved
      * `zone_ids` - the deny zones the position is in, or the allow zones it
        is outside of
      * `distance_cm` - to the edge that matters, when the boundary is a
        single rectangle (`nil` for anything compound)
    """
    defstruct [:state, :boundary_id, :reason, zone_ids: [], distance_cm: nil]

    @type t :: %__MODULE__{
            state: :permitted | :prohibited | :unavailable,
            boundary_id: String.t() | nil,
            reason: atom() | nil,
            zone_ids: [String.t()],
            distance_cm: float() | nil
          }
  end

  @type team :: :allies | :axis
  @type unavailable ::
          :unknown_layer
          | :not_this_layer
          | :missing_team
          | :sector_out_of_range
          | :invalid_cell

  @doc """
  Turns a boundary into rectangles on a layer, for the side whose sectors
  it counts (`team` is only needed when a zone uses `sectors`).

      iex> alias HllConditionalActions.Geofence
      iex> alias HllConditionalActions.Geofence.{Boundary, Maps}
      iex> {:ok, b} = Boundary.cast(%{"id" => "lastcap", "zones" => [%{"id" => "last", "sectors" => [5]}]})
      iex> kursk = Maps.layer(:hll, "kursk_warfare")
      iex> {:ok, resolved} = Geofence.resolve(b, kursk, :allies)
      iex> [%{mode: :deny, rects: [rect]}] = resolved.zones
      iex> rect.y_min
      59520.0
      iex> Geofence.resolve(b, kursk, nil)
      {:unavailable, :missing_team}
  """
  @spec resolve(Boundary.t(), Layer.t() | nil, team() | String.t() | nil) ::
          {:ok, Resolved.t()} | {:unavailable, unavailable()}
  def resolve(boundary, layer, team \\ nil)

  def resolve(%Boundary{}, nil, _team), do: {:unavailable, :unknown_layer}

  def resolve(%Boundary{} = boundary, %Layer{} = layer, team) do
    team = normalize_team(team)

    with :ok <- applies(boundary, layer),
         {:ok, zones} <- resolve_zones(boundary.zones, layer, team) do
      {:ok, %Resolved{boundary_id: boundary.id, layer_id: layer.id, team: team, zones: zones}}
    end
  end

  @doc """
  Whether a position is permitted by a resolved boundary.

  `tolerance_cm` gives the player the benefit of the doubt at the edges:
  allow zones grow and deny zones shrink by that much.

      iex> alias HllConditionalActions.Geofence
      iex> alias HllConditionalActions.Geofence.{Boundary, Maps}
      iex> {:ok, b} = Boundary.cast(%{"id" => "e5", "zones" => [%{"id" => "e5", "cells" => ["E5"]}]})
      iex> {:ok, r} = Geofence.resolve(b, Maps.layer(:hll, "kursk_warfare"))
      iex> Geofence.evaluate(r, {-10_000, -10_000, 0}).state
      :prohibited
      iex> Geofence.evaluate(r, {500, 0}).state
      :permitted
      iex> Geofence.evaluate(r, {-100, -100}, tolerance_cm: 200).state
      :permitted
  """
  @spec evaluate(Resolved.t(), term(), keyword()) :: Evaluation.t()
  def evaluate(%Resolved{} = resolved, position, opts \\ []) do
    tolerance = Keyword.get(opts, :tolerance_cm, 0)

    case point(position) do
      {:ok, point} -> evaluate_point(resolved, point, tolerance)
      :error -> unavailable(resolved.boundary_id, :invalid_position)
    end
  end

  @doc """
  `resolve/3` and `evaluate/3` in one go; a boundary that cannot be resolved
  evaluates as `:unavailable` with the reason.
  """
  @spec check(Boundary.t(), Layer.t() | nil, team() | String.t() | nil, term(), keyword()) ::
          Evaluation.t()
  def check(%Boundary{} = boundary, layer, team, position, opts \\ []) do
    case resolve(boundary, layer, team) do
      {:ok, resolved} -> evaluate(resolved, position, opts)
      {:unavailable, reason} -> unavailable(boundary.id, reason)
    end
  end

  # ── Resolution ─────────────────────────────────────────────────────────────

  defp applies(boundary, layer) do
    in_scope? =
      scope_ok?(boundary.game_modes, layer.mode) and scope_ok?(boundary.maps, layer.map) and
        scope_ok?(boundary.layers, String.downcase(layer.id))

    if in_scope?, do: :ok, else: {:unavailable, :not_this_layer}
  end

  defp scope_ok?([], _value), do: true
  defp scope_ok?(allowed, value), do: value in allowed

  defp resolve_zones(zones, layer, team) do
    Enum.reduce_while(zones, {:ok, []}, fn zone, {:ok, acc} ->
      case zone_rects(zone, layer, team) do
        {:ok, rects} ->
          {:cont,
           {:ok, [%{id: zone.id, mode: String.to_existing_atom(zone.mode), rects: rects} | acc]}}

        {:unavailable, _reason} = unavailable ->
          {:halt, unavailable}
      end
    end)
    |> case do
      {:ok, resolved} -> {:ok, Enum.reverse(resolved)}
      unavailable -> unavailable
    end
  end

  defp zone_rects(zone, layer, team) do
    with {:ok, cells} <- cell_rects(zone.cells, layer),
         {:ok, sectors} <- sector_rects(zone.sectors, layer, team) do
      {:ok, Enum.map(zone.rects, &Rect.from_list/1) ++ cells ++ sectors}
    end
  end

  defp cell_rects(cells, layer) do
    Enum.reduce_while(cells, {:ok, []}, fn cell, {:ok, acc} ->
      case Grid.cell(layer, cell) do
        {:ok, rect} -> {:cont, {:ok, acc ++ [rect]}}
        {:error, :invalid_cell} -> {:halt, {:unavailable, :invalid_cell}}
      end
    end)
  end

  defp sector_rects([], _layer, _team), do: {:ok, []}
  defp sector_rects(_sectors, _layer, nil), do: {:unavailable, :missing_team}

  defp sector_rects(sectors, layer, team) do
    ordered = sectors_from_home(layer, team)

    if Enum.all?(sectors, &(&1 in 1..length(ordered)//1)),
      do: {:ok, Enum.map(sectors, &Enum.at(ordered, &1 - 1).bounds)},
      else: {:unavailable, :sector_out_of_range}
  end

  @doc """
  A layer's sectors in the order a side meets them, its own first.

      iex> alias HllConditionalActions.Geofence
      iex> alias HllConditionalActions.Geofence.Maps
      iex> utah = Maps.layer(:hll, "utahbeach_warfare")
      iex> utah |> Geofence.sectors_from_home(:allies) |> Enum.map(& &1.owner)
      [:allies, :allies, nil, :axis, :axis]
  """
  @spec sectors_from_home(Layer.t(), team()) :: [Layer.sector()]
  def sectors_from_home(%Layer{} = layer, team) do
    {key, order} =
      case Map.get(layer.home, team) do
        :left -> {&elem(Rect.center(&1.bounds), 0), :asc}
        :right -> {&elem(Rect.center(&1.bounds), 0), :desc}
        :top -> {&elem(Rect.center(&1.bounds), 1), :asc}
        :bottom -> {&elem(Rect.center(&1.bounds), 1), :desc}
      end

    Enum.sort_by(layer.sectors, key, order)
  end

  # ── Evaluation ─────────────────────────────────────────────────────────────

  defp evaluate_point(resolved, point, tolerance) do
    allow = for %{mode: :allow} = z <- resolved.zones, do: grow_zone(z, tolerance)
    deny = for %{mode: :deny} = z <- resolved.zones, do: grow_zone(z, -tolerance)

    denied = for z <- deny, Enum.any?(z.rects, &Rect.contains?(&1, point)), do: z.id

    inside_allowed =
      for z <- allow, Enum.any?(z.rects, &Rect.contains?(&1, point)), do: z.id

    {state, reason, zone_ids} =
      cond do
        denied != [] ->
          {:prohibited, :denied_zone, denied}

        allow != [] and inside_allowed == [] ->
          {:prohibited, :outside_allowed_zones, Enum.map(allow, & &1.id)}

        true ->
          {:permitted, nil, inside_allowed}
      end

    %Evaluation{
      state: state,
      boundary_id: resolved.boundary_id,
      reason: reason,
      zone_ids: zone_ids,
      distance_cm: distance(allow ++ deny, point)
    }
  end

  defp grow_zone(zone, cm),
    do: %{zone | rects: zone.rects |> Enum.map(&Rect.grow(&1, cm)) |> Enum.reject(&is_nil/1)}

  # A distance only means something when the boundary is one rectangle: an
  # edge of a compound shape may lie inside another of its parts.
  defp distance([%{rects: [rect]}], point), do: Rect.distance_to_edge(rect, point)
  defp distance(_zones, _point), do: nil

  defp unavailable(boundary_id, reason),
    do: %Evaluation{state: :unavailable, boundary_id: boundary_id, reason: reason}

  defp point(%{"x" => x, "y" => y}), do: point({x, y})
  defp point({x, y, z}) when is_number(z), do: point({x, y})
  defp point({x, y}) when is_number(x) and is_number(y), do: {:ok, {x, y}}
  defp point(_other), do: :error

  defp normalize_team(team) when team in [:allies, "allies"], do: :allies
  defp normalize_team(team) when team in [:axis, "axis"], do: :axis
  defp normalize_team(_team), do: nil
end
