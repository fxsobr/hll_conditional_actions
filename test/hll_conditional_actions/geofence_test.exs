defmodule HllConditionalActions.GeofenceTest do
  use ExUnit.Case, async: true

  alias HllConditionalActions.Geofence
  alias HllConditionalActions.Geofence.Boundary
  alias HllConditionalActions.Geofence.Grid
  alias HllConditionalActions.Geofence.Layer
  alias HllConditionalActions.Geofence.Maps
  alias HllConditionalActions.Geofence.Rect
  alias HllConditionalActions.Geofence.Zone

  doctest Geofence
  doctest Rect
  doctest Grid
  doctest Maps
  doctest Boundary

  defp boundary!(attrs) do
    {:ok, boundary} = Boundary.cast(attrs)
    boundary
  end

  defp kursk, do: Maps.layer(:hll, "kursk_warfare")

  describe "the map data" do
    test "every layer of the game is there, with its sectors and objectives" do
      layers = Maps.layers(:hll)

      assert length(layers) == 165
      assert Maps.source(:hll) =~ "hllrcon"
      assert Maps.layers(:hllv) == []

      for %Layer{mode: mode} = layer <- layers, mode in ~w(warfare offensive) do
        assert length(layer.sectors) == 5, layer.id
        assert layer.side_cm >= 198_000.0 and layer.side_cm <= 202_000.0
        map = Layer.map_rect(layer)

        for sector <- layer.sectors, objective <- sector.objectives do
          assert Rect.contains?(sector.bounds, Rect.center(objective.soft)), layer.id
          assert Rect.contains?(objective.soft, objective.hard), "#{layer.id} #{objective.name}"
          assert Rect.contains?(map, objective.hard), "#{layer.id} #{objective.name}"
        end
      end
    end

    test "each side's first sector is its own, and the sides start from opposite edges" do
      opposite = %{left: :right, right: :left, top: :bottom, bottom: :top}

      for %Layer{mode: "warfare"} = layer <- Maps.layers(:hll) do
        assert opposite[layer.home.allies] == layer.home.axis, layer.id

        for team <- [:allies, :axis] do
          [first | _] = ordered = Geofence.sectors_from_home(layer, team)
          assert first.owner == team, "#{layer.id} #{team}"
          assert List.last(ordered).owner != team
        end
      end
    end
  end

  describe "the grid" do
    test "the hundred squares cover the map, A1 at the top left" do
      layer = kursk()

      for column <- ~w(A B C D E F G H I J), row <- 1..10 do
        {:ok, rect} = Grid.cell(layer, "#{column}#{row}")
        assert Grid.cell_at(layer, Rect.center(rect)) == "#{column}#{row}.5"
      end

      {:ok, a1} = Grid.cell(layer, "A1")
      {:ok, j10} = Grid.cell(layer, "J10")
      assert {a1.x_min, a1.y_min} == {-99_200.0, -99_200.0}
      assert {j10.x_max, j10.y_max} == {99_200.0, 99_200.0}
    end

    test "a numpad ninth sits where the keyboard puts it" do
      {:ok, square} = Grid.cell(kursk(), "E5")
      {:ok, top_left} = Grid.cell(kursk(), "E5.7")
      {:ok, bottom_right} = Grid.cell(kursk(), "E5.3")

      assert {top_left.x_min, top_left.y_min} == {square.x_min, square.y_min}
      assert {bottom_right.x_max, bottom_right.y_max} == {square.x_max, square.y_max}
    end
  end

  describe "a boundary" do
    test "deny zones are cut out of the allowed area" do
      boundary =
        boundary!(%{
          "id" => "midcap",
          "zones" => [
            %{"id" => "playable", "mode" => "allow", "cells" => ["C1", "D1", "E1"]},
            %{
              "id" => "house",
              "mode" => "deny",
              "rects" => [[-60_000, -99_000, -55_000, -95_000]]
            }
          ]
        })

      check = &Geofence.check(boundary, kursk(), nil, &1)

      assert %{state: :permitted, zone_ids: ["playable"]} = check.({-50_000, -90_000})

      assert %{state: :prohibited, reason: :denied_zone, zone_ids: ["house"]} =
               check.({-57_000, -97_000})

      assert %{state: :prohibited, reason: :outside_allowed_zones, zone_ids: ["playable"]} =
               check.({0, 0})

      # Compound: no distance.
      assert check.({-50_000, -90_000}).distance_cm == nil
    end

    test "one rectangle gives the distance to its edge" do
      boundary =
        boundary!(%{"id" => "box", "zones" => [%{"id" => "b", "rects" => [[0, 0, 1000, 1000]]}]})

      assert %{state: :prohibited, distance_cm: 300.0} =
               Geofence.check(boundary, kursk(), nil, %{"x" => 300, "y" => 500, "z" => 12})

      assert %{state: :permitted, distance_cm: 500.0} =
               Geofence.check(boundary, kursk(), nil, {1500, 500})
    end

    test "the enemy's last sector, for each side" do
      boundary = boundary!(%{"id" => "lastcap", "zones" => [%{"id" => "last", "sectors" => [5]}]})
      layer = kursk()
      # Kursk: the allies start at the top, the axis at the bottom.
      top = {0, -80_000}
      bottom = {0, 80_000}

      assert Geofence.check(boundary, layer, :allies, bottom).state == :prohibited
      assert Geofence.check(boundary, layer, :allies, top).state == :permitted
      assert Geofence.check(boundary, layer, "axis", top).state == :prohibited
      assert Geofence.check(boundary, layer, :axis, bottom).state == :permitted
    end

    test "what cannot be resolved is unavailable, never a violation" do
      lastcap = boundary!(%{"id" => "lastcap", "zones" => [%{"id" => "last", "sectors" => [5]}]})
      sixth = boundary!(%{"id" => "sixth", "zones" => [%{"id" => "z", "sectors" => [6]}]})

      assert %{state: :unavailable, reason: :sector_out_of_range} =
               Geofence.check(sixth, kursk(), :allies, {0, 0})

      assert %{state: :unavailable, reason: :unknown_layer} =
               Geofence.check(lastcap, Maps.layer(:hll, "nowhere"), :allies, {0, 0})

      assert %{state: :unavailable, reason: :missing_team} =
               Geofence.check(lastcap, kursk(), nil, {0, 0})

      foy_only =
        boundary!(%{
          "id" => "foy",
          "maps" => ["Foy"],
          "zones" => [%{"id" => "z", "cells" => ["E5"]}]
        })

      assert %{state: :unavailable, reason: :not_this_layer} =
               Geofence.check(foy_only, kursk(), nil, {-100, -100})

      assert %{state: :prohibited} =
               Geofence.check(foy_only, Maps.layer(:hll, "foy_warfare"), nil, {-100, -100})

      box = boundary!(%{"id" => "box", "zones" => [%{"id" => "b", "cells" => ["A1"]}]})
      {:ok, resolved} = Geofence.resolve(box, kursk())

      for bad <- [nil, %{"x" => "a", "y" => 1}, {1}, "E5"] do
        assert %{state: :unavailable, reason: :invalid_position} =
                 Geofence.evaluate(resolved, bad)
      end
    end

    test "tolerance favours the player at both kinds of edge" do
      boundary =
        boundary!(%{
          "id" => "t",
          "zones" => [
            %{"id" => "in", "mode" => "allow", "rects" => [[0, 0, 10_000, 10_000]]},
            %{"id" => "out", "mode" => "deny", "rects" => [[4000, 4000, 6000, 6000]]}
          ]
        })

      {:ok, r} = Geofence.resolve(boundary, kursk())

      # Just outside the allowed box, just inside the denied one.
      assert Geofence.evaluate(r, {10_100, 1000}).state == :prohibited
      assert Geofence.evaluate(r, {10_100, 1000}, tolerance_cm: 200).state == :permitted
      assert Geofence.evaluate(r, {4100, 5000}).state == :prohibited
      assert Geofence.evaluate(r, {4100, 5000}, tolerance_cm: 200).state == :permitted
      # A deny zone shrunk to nothing is gone.
      assert Geofence.evaluate(r, {5000, 5000}, tolerance_cm: 1500).state == :permitted
    end
  end

  describe "a zone's validation" do
    test "rejects cells off the grid, odd sectors, flat rectangles and empty zones" do
      errors = fn attrs ->
        %Zone{}
        |> Zone.changeset(Map.put(attrs, "id", "z"))
        |> Ecto.Changeset.traverse_errors(fn {m, _} -> m end)
      end

      assert %{cells: [_]} = errors.(%{"cells" => ["E5", "K1"]})
      assert %{sectors: [_]} = errors.(%{"sectors" => [0]})
      assert %{rects: [_]} = errors.(%{"rects" => [[0, 0, 0, 10]]})
      assert %{rects: ["draw an area, or pick cells or sectors"]} = errors.(%{})
      assert %{mode: [_]} = errors.(%{"mode" => "maybe", "cells" => ["E5"]})
      assert errors.(%{"cells" => [" e5.7 "]}) == %{}
    end

    test "a boundary needs unique zone ids" do
      assert {:error, changeset} =
               Boundary.cast(%{
                 "id" => "b",
                 "zones" => [%{"id" => "z", "cells" => ["E5"]}, %{"id" => "z", "cells" => ["E6"]}]
               })

      assert %{zones: ["zone ids must be unique"]} =
               Ecto.Changeset.traverse_errors(changeset, fn {m, _} -> m end)
    end
  end

  test "live positions from a Utah Beach match fall on the map" do
    # Taken from CRCON's detailed player list during utahbeach_warfare_night.
    utah = Maps.layer(:hll, "utahbeach_warfare_night")

    for {x, y} <- [{-90_358, -45_529}, {82_947, 57_949}, {21_707.5, 12_562.7}, {-22_624, 57_346}] do
      assert Grid.cell_at(utah, {x, y}) != nil
    end
  end
end
