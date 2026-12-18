defmodule HllConditionalActions.GeofencesTest do
  use HllConditionalActions.DataCase, async: false

  import HllConditionalActions.Fixtures
  import Req.Test, only: [set_req_test_to_shared: 1]

  alias HllConditionalActions.Engine.Context
  alias HllConditionalActions.Engine.Executor
  alias HllConditionalActions.Geofences
  alias HllConditionalActions.Geofences.Event
  alias HllConditionalActions.Geofences.Fence
  alias HllConditionalActions.Geofences.Watcher

  doctest HllConditionalActions.Geofences.Live
  doctest HllConditionalActions.Geofences, only: [key_from_name: 1, template: 2, sessions: 1]
  doctest HllConditionalActions.Geofences.ReplayChunk
  doctest HllConditionalActions.Geofences.Notify
  alias HllConditionalActions.Rules.Action

  setup :set_req_test_to_shared

  @lastcap %{
    "id" => "lastcap",
    "zones" => [%{"id" => "last", "sectors" => [5]}]
  }

  defp fence_attrs(attrs \\ %{}) do
    Map.merge(
      %{
        "key" => "lastcap",
        "name" => "Lastcap",
        "boundary" => @lastcap,
        "activation" => "always",
        "action" => "punish",
        "grace_seconds" => 0,
        "message" => "{area}: out!"
      },
      attrs
    )
  end

  describe "areas" do
    test "an event of an area deleted meanwhile is still recorded, with its name" do
      server = server_fixture()
      {:ok, fence} = Geofences.create_fence(server.id, fence_attrs())
      {:ok, _deleted} = Geofences.delete_fence(fence)

      event = Geofences.record(fence, "left", player_id: "p1", player_name: "Ana", seconds: 12)

      assert event.geofence_id == nil
      assert event.geofence_name == fence.name
    end

    test "are created from a map or from JSON, and the boundary is checked" do
      server = server_fixture()

      assert {:ok, %Fence{key: "lastcap", boundary: %{"zones" => [%{"sectors" => [5]}]}}} =
               Geofences.create_fence(server.id, fence_attrs())

      assert {:ok, _fence} =
               Geofences.create_fence(
                 server.id,
                 fence_attrs(%{
                   "key" => "E5",
                   "boundary" => ~s({"id":"e5","zones":[{"id":"z","cells":["e5"]}]})
                 })
               )

      assert {:error, changeset} =
               Geofences.create_fence(
                 server.id,
                 fence_attrs(%{"key" => "bad", "boundary" => "{nope"})
               )

      assert %{boundary: ["is not valid JSON"]} = errors_on(changeset)

      assert {:error, changeset} =
               Geofences.create_fence(
                 server.id,
                 fence_attrs(%{
                   "key" => "off",
                   "boundary" => %{"id" => "x", "zones" => [%{"id" => "z", "cells" => ["K1"]}]}
                 })
               )

      assert %{boundary: [message]} = errors_on(changeset)
      assert message =~ "off the grid"

      assert {:error, changeset} = Geofences.create_fence(server.id, fence_attrs())
      assert %{key: ["another area already uses this key"]} = errors_on(changeset)

      assert server.id |> Geofences.list_fences() |> Enum.map(& &1.key) |> Enum.sort() == [
               "e5",
               "lastcap"
             ]
    end

    test "a rule turns one on and off; renewing records nothing" do
      server = server_fixture()
      {:ok, _} = Geofences.create_fence(server.id, fence_attrs(%{"activation" => "rules"}))
      now = ~U[2026-12-17 20:00:00Z]

      assert {:ok, fence} = Geofences.activate(server.id, "LastCap", 5, now)
      assert fence.active_until == ~U[2026-12-17 20:05:00Z]
      assert Fence.active?(fence, now)

      # A shorter renewal keeps the longer time.
      assert {:ok, fence} = Geofences.activate(server.id, "lastcap", 2, DateTime.add(now, 60))
      assert fence.active_until == ~U[2026-12-17 20:05:00Z]

      assert {:ok, fence} = Geofences.deactivate(server.id, "lastcap", now)
      refute Fence.active?(fence, now)

      assert ["deactivated", "activated"] ==
               server.id |> Geofences.list_events() |> Enum.map(& &1.kind)

      assert {:error, :not_found} = Geofences.activate(server.id, "nope", 5)
      {:ok, _} = Geofences.create_fence(server.id, fence_attrs(%{"key" => "always"}))
      assert {:error, :always_on} = Geofences.activate(server.id, "always", 5)
    end

    test "the rules action turns an area on, and is skipped when there is none" do
      server = server_fixture()
      {:ok, _} = Geofences.create_fence(server.id, fence_attrs(%{"activation" => "rules"}))
      context = Context.build(server, :periodic)

      on = %Action{
        type: :activate_geofence,
        parameters: %{"geofence" => "lastcap", "duration_minutes" => 3}
      }

      assert [%{status: :ok, detail: "lastcap - 3 min"}] = Executor.run([on], context)
      assert [fence] = Geofences.list_fences(server.id)
      assert Fence.active?(fence, DateTime.utc_now())

      missing = %Action{type: :activate_geofence, parameters: %{"geofence" => "nope"}}
      assert [%{status: :skipped}] = Executor.run([missing], context)

      off = %Action{type: :deactivate_geofence, parameters: %{"geofence" => "lastcap"}}
      assert [%{status: :ok}] = Executor.run([off], context)
      refute Fence.active?(hd(Geofences.list_fences(server.id)), DateTime.utc_now())

      bare = server_fixture(%{features: [:rules]})

      assert [%{status: :skipped, detail: detail}] =
               Executor.run([on], Context.build(bare, :periodic))

      assert detail =~ "not installed"
    end

    test "old events are pruned" do
      server = server_fixture()
      {:ok, fence} = Geofences.create_fence(server.id, fence_attrs())
      Geofences.record(fence, "entered", player_id: "p1")
      old = Geofences.record(fence, "entered", player_id: "p2")

      Repo.update_all(from(e in Event, where: e.id == ^old.id),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), -15, :day)]
      )

      assert Geofences.prune_events() == 1
      assert [%{player_id: "p1"}] = Geofences.list_events(server.id)
    end
  end

  describe "across servers" do
    test "an area is copied to another server, exemptions and all, but not twice" do
      from = server_fixture()
      to = server_fixture()

      {:ok, fence} =
        Geofences.create_fence(
          from.id,
          fence_attrs(%{"exemptions" => %{"exempt_vip" => "true", "exempt_flags" => "🛡"}})
        )

      assert {:ok, copy} = Geofences.copy_fence(fence, to.id)
      assert copy.server_id == to.id
      assert copy.key == "lastcap"
      assert copy.boundary == fence.boundary
      assert copy.exemptions.exempt_vip
      assert copy.exemptions.exempt_flags == ["🛡"]

      assert {:error, _changeset} = Geofences.copy_fence(fence, to.id)

      assert [_, _] = Geofences.list_fences_for_servers([from.id, to.id])
    end

    test "the rules that turn an area on are found by its name in rules" do
      server = server_fixture()
      other = server_fixture()

      turns_on =
        rule_fixture(%{
          server_id: server.id,
          actions: [
            %{
              type: :activate_geofence,
              parameters: %{"geofence" => " LastCap ", "duration_minutes" => 30}
            }
          ]
        })

      _elsewhere =
        rule_fixture(%{
          server_id: other.id,
          actions: [
            %{
              type: :activate_geofence,
              parameters: %{"geofence" => "lastcap", "duration_minutes" => 30}
            }
          ]
        })

      _off =
        rule_fixture(%{
          server_id: server.id,
          actions: [%{type: :deactivate_geofence, parameters: %{"geofence" => "lastcap"}}]
        })

      assert %{"lastcap" => [rule]} = Geofences.rules_by_key(server)
      assert rule.id == turns_on.id
    end
  end

  describe "the watcher" do
    setup do
      test_pid = self()

      Req.Test.stub(HllConditionalActions.Crcon, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        result =
          case conn.request_path do
            "/api/get_gamestate" ->
              %{
                "current_map" => %{"id" => "kursk_warfare"},
                "allied_score" => 4,
                "axis_score" => 1,
                "num_allied_players" => 20,
                "num_axis_players" => 15
              }

            "/api/get_detailed_players" ->
              %{
                "players" => %{
                  # Allies in the enemy's last sector (the bottom of Kursk).
                  "p1" => %{
                    "player_id" => "p1",
                    "name" => "Ana",
                    "team" => "allies",
                    "role" => "Crewman",
                    "unit_name" => "Able",
                    "world_position" => %{"x" => 0.0, "y" => 80_000.0, "z" => 0.0}
                  },
                  # Axis at home there: allowed.
                  "p2" => %{
                    "player_id" => "p2",
                    "name" => "Xu",
                    "team" => "axis",
                    "world_position" => %{"x" => 0.0, "y" => 80_000.0, "z" => 0.0}
                  },
                  # On the spawn screen.
                  "p3" => %{
                    "player_id" => "p3",
                    "name" => "Bo",
                    "team" => "allies",
                    "world_position" => %{"x" => 0.0, "y" => 0.0, "z" => 0.0}
                  }
                }
              }

            path ->
              send(test_pid, {:crcon, path, Jason.decode!(body)})
              true
          end

        Req.Test.json(conn, %{"result" => result, "failed" => false, "error" => nil})
      end)

      server = server_fixture()
      Geofences.subscribe(server.id)
      %{server: server}
    end

    test "in test mode it records what it would do and sends nothing", %{server: server} do
      {:ok, _} = Geofences.create_fence(server.id, fence_attrs())
      start_supervised!({Watcher, server: server, manual: true})

      status = Watcher.run_once(server.id)

      assert %{state: :watching, layer: "kursk_warfare", players: 2, inside: 1, dry_run: true} =
               status

      assert [
               %{kind: "punished", simulated: true, player_name: "Ana", cell: "F10.7"},
               %{kind: "entered"}
             ] =
               Geofences.list_events(server.id)

      refute_received {:crcon, _path, _body}
      assert_received {:geofence_event, %Event{kind: "entered"}}
    end

    test "live, it kills through CRCON", %{server: server} do
      {:ok, _} = Geofences.save_settings(Geofences.get_settings(server.id), %{dry_run: false})
      {:ok, _} = Geofences.create_fence(server.id, fence_attrs())
      start_supervised!({Watcher, server: server, manual: true})

      Watcher.run_once(server.id)

      assert_received {:crcon, "/api/punish", %{"player_id" => "p1", "reason" => "Lastcap"}}
      assert [%{kind: "punished", simulated: false} | _] = Geofences.list_events(server.id)
    end

    test "with no area on it reads nothing", %{server: server} do
      {:ok, _} = Geofences.create_fence(server.id, fence_attrs(%{"activation" => "rules"}))
      start_supervised!({Watcher, server: server, manual: true})

      assert %{state: :idle} = Watcher.run_once(server.id)
      assert Geofences.list_events(server.id) == []
    end

    test "an area turned on by a rule is picked up", %{server: server} do
      {:ok, _} = Geofences.create_fence(server.id, fence_attrs(%{"activation" => "rules"}))
      start_supervised!({Watcher, server: server, manual: true})
      assert %{state: :idle} = Watcher.run_once(server.id)

      {:ok, _} = Geofences.activate(server.id, "lastcap", 5)
      # The watcher reloads on the broadcast; a call after it sees the change.
      _ = Geofences.status(server.id)
      assert %{state: :watching, inside: 1} = Watcher.run_once(server.id)
    end

    test "an entry is recorded where it happened, and the trail and reading kept", %{
      server: server
    } do
      {:ok, _} = Geofences.create_fence(server.id, fence_attrs(%{"action" => "observe"}))
      start_supervised!({Watcher, server: server, manual: true})
      Watcher.run_once(server.id)

      assert [%{kind: "entered", x: +0.0, y: 80_000.0}] = Geofences.list_events(server.id)

      assert %{layer: "kursk_warfare", points: [{_at, +0.0, 80_000.0}]} =
               Watcher.trail(server.id, "p1")

      assert Watcher.trail(server.id, "p3") == nil

      assert %{game: %{allied_score: 4, players: 35}, players: [_, _, _]} =
               Watcher.reading(server.id)
    end

    test "areas that follow the score or the player count", %{server: server} do
      {:ok, _} =
        Geofences.create_fence(
          server.id,
          fence_attrs(%{"activation" => "score", "min_lead" => 4, "action" => "observe"})
        )

      start_supervised!({Watcher, server: server, manual: true})
      # 4-1 is a lead of 3: not enough.
      assert %{state: :idle} = Watcher.run_once(server.id)

      [fence] = Geofences.list_fences(server.id)
      {:ok, _} = Geofences.update_fence(fence, %{min_lead: 3})
      _ = Geofences.status(server.id)
      assert %{state: :watching, inside: 1} = Watcher.run_once(server.id)

      {:ok, _} = Geofences.update_fence(fence, %{activation: "players", max_players: 30})
      _ = Geofences.status(server.id)
      assert %{state: :idle} = Watcher.run_once(server.id)

      {:ok, _} =
        Geofences.update_fence(Geofences.get_fence(server.id, fence.id), %{max_players: 40})

      _ = Geofences.status(server.id)
      assert %{state: :watching} = Watcher.run_once(server.id)
    end

    test "only the roles picked, and the side ahead", %{server: server} do
      {:ok, _} =
        Geofences.create_fence(
          server.id,
          fence_attrs(%{"roles" => ["rifleman"], "action" => "observe"})
        )

      start_supervised!({Watcher, server: server, manual: true})
      assert %{inside: 0} = Watcher.run_once(server.id)

      [fence] = Geofences.list_fences(server.id)
      {:ok, _} = Geofences.update_fence(fence, %{roles: ["crewman"], teams: "leading"})
      _ = Geofences.status(server.id)
      # The Allies lead 4-1: Ana, a crewman, is covered.
      assert %{inside: 1} = Watcher.run_once(server.id)
    end

    test "a repeat offender is kicked instead of killed", %{server: server} do
      {:ok, fence} =
        Geofences.create_fence(
          server.id,
          fence_attrs(%{"repeat_days" => 7, "repeat_kick_at" => 2})
        )

      Geofences.record(fence, "entered", simulated: true, player_id: "p1", player_name: "Ana")
      start_supervised!({Watcher, server: server, manual: true})
      Watcher.run_once(server.id)

      assert [%{kind: "kicked", simulated: true}, %{kind: "entered"} | _] =
               Geofences.list_events(server.id)
    end

    test "recording the replay keeps a frame every ten seconds, saved a minute at a time", %{
      server: server
    } do
      {:ok, _} =
        Geofences.save_settings(Geofences.get_settings(server.id), %{record_replay: true})

      start_supervised!({Watcher, server: server, manual: true})
      t0 = ~U[2026-12-18 20:00:00Z]

      # Every five seconds for a minute: twelve readings, six frames.
      for s <- 0..55//5, do: Watcher.run_once(server.id, DateTime.add(t0, s))

      assert [%{layer: "kursk_warfare", from: from, to: to}] =
               Geofences.replay_sessions(server.id, DateTime.add(t0, 120))

      assert {from, to} == {t0, DateTime.add(t0, 50)}

      assert %{layer: "kursk_warfare", frames: [{first, players} | _] = frames} =
               Geofences.replay(server.id, t0, DateTime.add(t0, 60))

      assert length(frames) == 6
      assert first == DateTime.to_unix(t0)
      # Bo, on the spawn screen, is not in it.
      assert players |> Enum.map(& &1.name) |> Enum.sort() == ["Ana", "Xu"]
      assert Geofences.replay?(server.id, t0, DateTime.add(t0, 10))
      refute Geofences.replay?(server.id, DateTime.add(t0, 600), DateTime.add(t0, 900))
    end

    test "with track_always it reads positions even with no area on", %{server: server} do
      {:ok, _} =
        Geofences.save_settings(Geofences.get_settings(server.id), %{track_always: true})

      start_supervised!({Watcher, server: server, manual: true})
      assert %{state: :tracking, players: 2} = Watcher.run_once(server.id)
      assert %{points: [_]} = Watcher.trail(server.id, "p2")
    end
  end

  describe "the replay" do
    test "keeps the spawns seen with the frames" do
      server = server_fixture()
      t0 = 1_797_000_000

      ana = %{
        id: "1",
        name: "Ana",
        team: :allies,
        role: nil,
        squad: "able",
        position: {100.0, 0.0, 0.0}
      }

      spawn = %{at: t0 + 3, id: "2", name: "Bo", team: :axis, squad: nil, x: 700.0, y: 0.0}

      {:ok, _} = Geofences.save_replay(server.id, "foy_warfare", [{t0, [ana]}], [spawn])

      assert %{spawns: [%{name: "Bo", team: :axis, x: 700, at: at}]} =
               Geofences.replay(server.id, DateTime.from_unix!(t0), DateTime.from_unix!(t0 + 60))

      assert at == t0 + 3
    end

    test "is kept a week, and its sessions follow the layer" do
      server = server_fixture()
      t0 = ~U[2026-12-10 20:00:00Z]

      ana = %{
        id: "1",
        name: "Ana",
        team: :allies,
        role: nil,
        squad: nil,
        position: {0.0, 0.0, 0.0}
      }

      frames = fn at -> for s <- 0..50//10, do: {DateTime.to_unix(at) + s, [ana]} end

      {:ok, _} = Geofences.save_replay(server.id, "foy_warfare", frames.(t0))
      {:ok, _} = Geofences.save_replay(server.id, "foy_warfare", frames.(DateTime.add(t0, 60)))
      {:ok, _} = Geofences.save_replay(server.id, "kursk_warfare", frames.(DateTime.add(t0, 120)))
      assert Geofences.save_replay(server.id, "foy_warfare", []) == :empty

      now = DateTime.add(t0, 1, :day)

      assert [%{layer: "kursk_warfare"}, %{layer: "foy_warfare", from: ^t0}] =
               Geofences.replay_sessions(server.id, now)

      # A stretch across both layers keeps the one most of it was on.
      assert %{layer: "foy_warfare", frames: frames} =
               Geofences.replay(server.id, t0, DateTime.add(t0, 180))

      assert length(frames) == 12
      assert Geofences.replay(server.id, DateTime.add(t0, -600), DateTime.add(t0, -60)) == nil

      assert Geofences.prune_replays(DateTime.add(t0, 6, :day)) == 0
      assert Geofences.prune_replays(DateTime.add(t0, 8, :day)) == 3
    end
  end

  describe "templates, summaries and stats" do
    test "a template is created, and again under a new key" do
      server = server_fixture()

      assert {:ok, %Fence{key: "tanks", roles: ["crewman", "tankcommander"]}} =
               Geofences.create_from_template(server.id, "tanks_last_sector", "Tanks")

      assert {:ok, %Fence{key: "tanks-2", name: "Tanks 2"}} =
               Geofences.create_from_template(server.id, "tanks_last_sector", "Tanks")

      for template <- Geofences.templates() do
        assert {:ok, _} = Geofences.create_from_template(server.id, template, template)
      end
    end

    test "summary, offenses, entry points and time inside" do
      server = server_fixture()
      {:ok, fence} = Geofences.create_fence(server.id, fence_attrs())
      now = DateTime.utc_now()

      for _ <- 1..2,
          do:
            Geofences.record(fence, "entered",
              simulated: true,
              player_id: "p1",
              player_name: "Ana",
              layer: "kursk_warfare",
              x: 10,
              y: 20
            )

      Geofences.record(fence, "entered", simulated: true, player_id: "p2", player_name: "Xu")
      Geofences.record(fence, "punished", simulated: true, player_id: "p1", player_name: "Ana")
      Geofences.record(fence, "left", simulated: false, player_id: "p1", seconds: 40)
      Geofences.record(fence, "left", simulated: false, player_id: "p1", seconds: 20)

      since = DateTime.add(now, -60)

      assert %{
               counts: %{"entered" => 3, "punished" => 1},
               players: 2,
               top: [%{player_id: "p1", name: "Ana", entries: 2} | _]
             } = Geofences.summary(server.id, since, simulated: true)

      assert %{"p1" => [_, _], "p2" => [_]} = Geofences.offenses(server.id, true)
      assert Geofences.offenses(server.id, false) == %{}
      assert [{10.0, 20.0}, {10.0, 20.0}] = Geofences.entry_points(server.id, "kursk", since)
      assert Geofences.entry_points(server.id, "foy", since) == []

      assert %{seconds: 60, episodes: 2, areas: [%{name: "Lastcap", seconds: 60}]} =
               Geofences.player_time("p1")

      assert %{"p1" => 60} = Geofences.time_between(server.id, since, DateTime.add(now, 60))
      # The episode ends are not listed as things that happened.
      refute Enum.any?(Geofences.list_events(server.id), &(&1.kind == "left"))
    end

    test "the areas a player breaks where they stand, for rules" do
      server = server_fixture()
      {:ok, _} = Geofences.create_fence(server.id, fence_attrs(%{"enabled" => true}))

      inside = %{"team" => "allies", "world_position" => %{"x" => 0.0, "y" => 80_000.0}}
      outside = %{"team" => "allies", "world_position" => %{"x" => 0.0, "y" => 10_000.0}}

      assert Geofences.areas_at(server.id, :hll, "kursk_warfare", inside) == ["lastcap"]
      assert Geofences.areas_at(server.id, :hll, "kursk_warfare", outside) == []
      assert Geofences.areas_at(server.id, :hll, nil, inside) == []

      context = %Context{
        profile: nil,
        trigger: :geofence_entered,
        server: server,
        player: inside,
        gamestate: %{"current_map" => %{"id" => "kursk_warfare"}},
        event: %{geofence: "lastcap", spawned: true}
      }

      alias HllConditionalActions.Engine.Evaluator
      assert Evaluator.field_value(:player_geofences, context) == ["lastcap"]
      assert Evaluator.field_value(:geofence_key, context) == "lastcap"
      assert Evaluator.field_value(:spawned_inside, context) == true
    end
  end
end
