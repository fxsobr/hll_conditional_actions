defmodule HllConditionalActions.Geofences.EnforcerTest do
  use ExUnit.Case, async: true

  alias HllConditionalActions.Geofence
  alias HllConditionalActions.Geofence.Boundary
  alias HllConditionalActions.Geofence.Maps
  alias HllConditionalActions.Geofences.Enforcer
  alias HllConditionalActions.Geofences.Fence
  alias HllConditionalActions.Rules.Exemptions

  doctest Fence

  @t0 ~U[2026-12-17 20:00:00Z]
  # Kursk: the allies start at the top; their sector 5 is the bottom row.
  @inside {0.0, 80_000.0, 0.0}
  @outside {0.0, 10_000.0, 10.0}

  defp area(attrs \\ %{}) do
    fence =
      struct(
        %Fence{
          id: 1,
          name: "Lastcap",
          key: "lastcap",
          activation: "always",
          teams: "both",
          action: "punish",
          message: "{area}: leave within {seconds}s",
          grace_seconds: 10,
          warning_count: 2,
          cooldown_seconds: 30,
          reset_after_seconds: 60,
          tolerance_cm: 0
        },
        attrs
      )

    {:ok, boundary} =
      Boundary.cast(%{"id" => "lastcap", "zones" => [%{"id" => "last", "sectors" => [5]}]})

    layer = Maps.layer(:hll, "kursk_warfare")

    resolved =
      Map.new([:allies, :axis], fn team ->
        {:ok, r} = Geofence.resolve(boundary, layer, team)
        {team, r}
      end)

    %{fence: fence, resolved: resolved}
  end

  defp player(position, attrs \\ %{}),
    do: Map.merge(%{id: "p1", name: "Ana", team: :allies, position: position}, attrs)

  defp at(seconds), do: DateTime.add(@t0, seconds)

  # Runs readings at the given seconds and returns every intent's kind, with
  # the second it came at.
  defp run(areas, readings, state \\ Enforcer.new()) do
    Enum.reduce(readings, {state, []}, fn {second, players}, {state, log} ->
      {state, intents} = Enforcer.step(state, areas, players, at(second))
      {state, log ++ Enum.map(intents, &{second, &1.kind})}
    end)
  end

  test "warn, then kill once the grace is over, then again after the cooldown" do
    a = area()
    readings = for s <- [0, 2, 4, 6, 8, 10, 12, 20, 40, 42], do: {s, [player(@inside)]}
    {_state, log} = run([a], readings)

    assert log == [
             {0, :entered},
             {0, :warn},
             {6, :warn},
             {10, :punish},
             {40, :punish}
           ]
  end

  test "the warning tells how long is left" do
    {_state, intents} = Enforcer.step(Enforcer.new(), [area()], [player(@inside)], @t0)
    assert [%{kind: :entered}, %{kind: :warn, text: "Lastcap: leave within 10s"}] = intents
  end

  test "stepping out for a moment does not give the grace back" do
    readings = [
      {0, [player(@inside)]},
      {5, [player(@outside)]},
      {8, [player(@inside)]},
      {10, [player(@inside)]}
    ]

    {_state, log} = run([area()], readings)
    assert {10, :punish} in log
    assert Enum.count(log, &match?({_, :entered}, &1)) == 1
  end

  test "staying out long enough clears the record" do
    readings = [
      {0, [player(@inside)]},
      {5, [player(@outside)]},
      {70, [player(@outside)]},
      {72, [player(@inside)]}
    ]

    {_state, log} = run([area()], readings)
    assert {72, :entered} in log
    assert {72, :warn} in log
  end

  test "with no grace the first reading inside kills" do
    {_state, log} = run([area(%{grace_seconds: 0})], [{0, [player(@inside)]}])
    assert log == [{0, :entered}, {0, :punish}]
  end

  test "kicks after the set number of kills" do
    a = area(%{grace_seconds: 0, kick_after: 2, cooldown_seconds: 10})
    readings = for s <- [0, 10, 20, 30, 40], do: {s, [player(@inside)]}
    {_state, log} = run([a], readings)
    assert log == [{0, :entered}, {0, :punish}, {10, :punish}, {20, :kick}]
  end

  test "warn only warns again every cooldown" do
    a = area(%{action: "warn", cooldown_seconds: 15})
    readings = for s <- [0, 5, 15, 20, 30], do: {s, [player(@inside)]}
    {_state, log} = run([a], readings)
    assert log == [{0, :entered}, {0, :warn}, {15, :warn}, {30, :warn}]
  end

  test "observe only records the entry" do
    {_state, log} =
      run([area(%{action: "observe"})], [{0, [player(@inside)]}, {30, [player(@inside)]}])

    assert log == [{0, :entered}]
  end

  test "sides, exemptions and players with no position are left alone" do
    exempt = area(%{exemptions: %Exemptions{exempt_flags: ["staff"]}})

    {_state, log} =
      run([exempt], [
        {0,
         [player(@inside, %{flags: ["Staff"]}), player(@inside, %{id: "p2", position: {0, 0, 0}})]}
      ])

    assert log == []

    # The axis start at the bottom: there it is their own first sector.
    {_state, log} = run([area()], [{0, [player(@inside, %{team: :axis})]}])
    assert log == []

    {_state, log} =
      run([area(%{teams: "axis"})], [{0, [player({0.0, -80_000.0, 0.0}, %{team: :allies})]}])

    assert log == []
  end

  test "a failed command is tried again five seconds later" do
    a = area(%{grace_seconds: 0, cooldown_seconds: 30})

    {state, [_entered, %{kind: :punish, key: key}]} =
      Enforcer.step(Enforcer.new(), [a], [player(@inside)], at(0))

    state = Enforcer.failed(state, key, :punish, at(0))

    {state, []} = Enforcer.step(state, [a], [player(@inside)], at(3))
    {_state, [%{kind: :punish}]} = Enforcer.step(state, [a], [player(@inside)], at(5))
  end

  test "an area that is no longer active forgets its episodes" do
    {state, _} = Enforcer.step(Enforcer.new(), [area()], [player(@inside)], at(0))
    assert Enforcer.inside(state) == [{1, "p1"}]
    {state, []} = Enforcer.step(state, [], [player(@inside)], at(2))
    assert state.episodes == %{}
  end
end
