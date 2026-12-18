defmodule HllConditionalActions.Geofences.SpawnsTest do
  use ExUnit.Case, async: true

  alias HllConditionalActions.Geofence.Maps
  alias HllConditionalActions.Geofences.Spawns

  doctest Spawns

  defp player(position),
    do: %{id: "a", name: "Ana", team: :allies, squad: "able", position: position}

  test "a jump no one can run or drive is a respawn; a first sight is not" do
    {seen, []} = Spawns.observe(Spawns.new(), [player({1000.0, 0.0, 0.0})], 100)
    # 600 metres in five seconds.
    assert {seen, [%{x: 61_000.0}]} = Spawns.observe(seen, [player({61_000.0, 0.0, 0.0})], 105)
    # Driving 50 metres in five seconds is not.
    assert {_seen, []} = Spawns.observe(seen, [player({66_000.0, 0.0, 0.0})], 110)

    # Dead where they fell, then 80 metres away two seconds later: a spawn.
    {seen, []} = Spawns.observe(Spawns.new(), [player({500.0, 0.0, 0.0})], 200)
    {seen, []} = Spawns.observe(seen, [player({1000.0, 0.0, 0.0})], 202)
    {seen, []} = Spawns.observe(seen, [player({1000.0, 0.0, 0.0})], 204)
    assert {_seen, [%{x: 9000.0}]} = Spawns.observe(seen, [player({9000.0, 0.0, 0.0})], 206)
  end

  test "near the side's own edge is its HQ, and old spawns fade, then go" do
    layer = Maps.layer(:hll, "carentan_warfare")
    edge = -layer.side_cm / 2

    spawn = fn at, x, squad ->
      %{at: at, id: "a", name: "Ana", team: :allies, squad: squad, x: x, y: 0.0}
    end

    spawns = [spawn.(0, edge + 5000, "able"), spawn.(10, edge + 5500, "baker")]
    assert [%{kind: :hq, recent?: true}] = Spawns.points(spawns, layer, 60)
    assert [%{kind: :hq, recent?: false}] = Spawns.points(spawns, layer, 300)
    assert Spawns.points(spawns, layer, 1000) == []
    assert Spawns.prune(spawns, 1000) == []
  end
end
