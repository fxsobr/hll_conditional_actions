defmodule HllConditionalActions.Geofences.EnforcerTest do
  use ExUnit.Case, async: true

  alias HllConditionalActions.Geofence
  alias HllConditionalActions.Geofence.Boundary
  alias HllConditionalActions.Geofence.Maps
  alias HllConditionalActions.Geofences.Enforcer
  alias HllConditionalActions.Geofences.Fence
  alias HllConditionalActions.Rules.Exemptions

  doctest Fence
  doctest Enforcer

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
  defp run(areas, readings, state \\ Enforcer.new(), opts \\ []) do
    Enum.reduce(readings, {state, []}, fn {second, players}, {state, log} ->
      {state, intents} = Enforcer.step(state, areas, players, at(second), nil, opts)
      {state, log ++ for(i <- intents, i.kind != :left, do: {second, i.kind})}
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

  test "an area that is no longer active forgets its episodes, telling the time inside" do
    {state, _} = Enforcer.step(Enforcer.new(), [area()], [player(@inside)], at(0))
    assert Enforcer.inside(state) == [{1, "p1"}]
    {state, [%{kind: :left, seconds: 2}]} = Enforcer.step(state, [], [player(@inside)], at(2))
    assert state.episodes == %{}
  end

  test "the time inside counts only while inside, and is told when the record clears" do
    a = area(%{action: "observe", reset_after_seconds: 30})

    {state, _} =
      run([a], [
        {0, [player(@inside)]},
        {10, [player(@outside)]},
        {20, [player(@inside)]},
        {25, [player(@outside)]}
      ])

    {_state, [%{kind: :left, seconds: 15}]} =
      Enforcer.step(state, [a], [player(@outside)], at(60))
  end

  test "roles: only the roles picked break the area; others count as out" do
    a = area(%{grace_seconds: 0, roles: ["crewman", "tankcommander"]})

    {_state, log} = run([a], [{0, [player(@inside, %{role: "rifleman"})]}])
    assert log == []

    {_state, log} = run([a], [{0, [player(@inside, %{role: "Crewman"})]}])
    assert log == [{0, :entered}, {0, :punish}]
  end

  test "leading: only the side ahead on points breaks the area" do
    a = area(%{grace_seconds: 0, teams: "leading"})
    ahead = [game: %{allied_score: 4, axis_score: 1}]
    behind = [game: %{allied_score: 1, axis_score: 4}]

    {_state, log} = run([a], [{0, [player(@inside)]}], Enforcer.new(), ahead)
    assert log == [{0, :entered}, {0, :punish}]

    {_state, log} = run([a], [{0, [player(@inside)]}], Enforcer.new(), behind)
    assert log == []
  end

  test "spawning inside with grace: the time to leave starts over" do
    a = area(%{grace_seconds: 10, warning_count: 1, spawn_inside: "grace"})

    readings = [
      {0, [player(@inside)]},
      {10, [player(@inside)]},
      # killed: on the spawn screen, then back inside at a garrison
      {12, [player(nil)]},
      {14, [player(@inside)]},
      {20, [player(@inside)]},
      {24, [player(@inside)]}
    ]

    {_state, log} = run([a], readings)
    assert log == [{0, :entered}, {0, :warn}, {10, :punish}, {14, :warn}, {24, :punish}]
  end

  test "spawning inside with warn only: warned, never killed, for that life" do
    a = area(%{grace_seconds: 0, cooldown_seconds: 10, spawn_inside: "warn"})

    readings = [
      {0, [player(nil)]},
      {2, [player(@inside)]},
      {12, [player(@inside)]},
      # leaves and comes back on foot: no longer the spawn
      {14, [player(@outside)]},
      {16, [player(@inside)]}
    ]

    {_state, log} = run([a], readings)
    assert log == [{2, :entered}, {2, :warn}, {12, :warn}, {16, :punish}]
  end

  test "a repeat offender is kicked, then banned, instead of killed" do
    a = area(%{grace_seconds: 0, repeat_days: 7, repeat_kick_at: 2, repeat_ban_at: 3})
    once = [offenses: %{"p1" => [at(-3600)]}]
    twice = [offenses: %{"p1" => [at(-3600), at(-7200)]}]
    long_ago = [offenses: %{"p1" => [DateTime.add(@t0, -8, :day)]}]

    assert {_, [{0, :entered}, {0, :kick}]} =
             run([a], [{0, [player(@inside)]}], Enforcer.new(), once)

    assert {_, [{0, :entered}, {0, :ban}]} =
             run([a], [{0, [player(@inside)]}], Enforcer.new(), twice)

    assert {_, [{0, :entered}, {0, :punish}]} =
             run([a], [{0, [player(@inside)]}], Enforcer.new(), long_ago)
  end

  test "a spawn is only a spawn after being seen without a position" do
    a = area(%{grace_seconds: 0, spawn_inside: "warn"})
    {_state, intents} = Enforcer.step(Enforcer.new(), [a], [player(@inside)], at(0))
    assert [%{kind: :entered, spawned?: false}, %{kind: :punish}] = intents
  end
end
