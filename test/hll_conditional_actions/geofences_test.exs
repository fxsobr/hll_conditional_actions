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
  doctest HllConditionalActions.Geofences, only: [key_from_name: 1]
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
              %{"current_map" => %{"id" => "kursk_warfare"}}

            "/api/get_detailed_players" ->
              %{
                "players" => %{
                  # Allies in the enemy's last sector (the bottom of Kursk).
                  "p1" => %{
                    "player_id" => "p1",
                    "name" => "Ana",
                    "team" => "allies",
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
  end
end
