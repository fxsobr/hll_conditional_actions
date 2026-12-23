defmodule HllConditionalActionsWeb.GeofenceLiveTest do
  use HllConditionalActionsWeb.ConnCase, async: false

  import HllConditionalActions.Fixtures
  import Phoenix.LiveViewTest

  alias HllConditionalActions.Geofences

  setup %{conn: conn} do
    user = user_fixture()
    conn = conn |> init_test_session(%{}) |> Plug.Conn.put_session(:user_id, user.id)

    # The page reads the server's map and players as it opens.
    Req.Test.set_req_test_to_shared()

    Req.Test.stub(HllConditionalActions.Crcon, fn conn ->
      result =
        case conn.request_path do
          "/api/get_gamestate" ->
            %{"current_map" => %{"id" => "kursk_warfare"}}

          "/api/get_detailed_players" ->
            %{
              "players" => %{
                "p1" => %{
                  "player_id" => "p1",
                  "name" => "Ana",
                  "team" => "allies",
                  "world_position" => %{"x" => 0.0, "y" => 80_000.0, "z" => 0.0}
                },
                "p2" => %{
                  "player_id" => "p2",
                  "name" => "Xu",
                  "team" => "axis",
                  "world_position" => %{"x" => 0.0, "y" => 80_000.0, "z" => 0.0}
                }
              }
            }

          _other ->
            true
        end

      Req.Test.json(conn, %{"result" => result, "failed" => false, "error" => nil})
    end)

    %{conn: conn}
  end

  # What an `.env` with SHOW_PLAYERS_ON_MAP=true sets; off by default.
  defp show_players(_context) do
    Application.put_env(:hll_conditional_actions, :show_players_on_map, true)

    on_exit(fn ->
      Application.put_env(:hll_conditional_actions, :show_players_on_map, false)
    end)
  end

  defp lastcap(server, attrs \\ %{}) do
    {:ok, fence} =
      Geofences.create_fence(
        server.id,
        Map.merge(
          %{
            "key" => "lastcap",
            "name" => "Lastcap",
            "activation" => "always",
            "boundary" => %{"id" => "lastcap", "zones" => [%{"id" => "z", "sectors" => [5]}]}
          },
          attrs
        )
      )

    fence
  end

  test "with one server, the areas page is that server's", %{conn: conn} do
    server = server_fixture()
    path = ~p"/servers/#{server.id}/geofences"
    assert {:error, {:live_redirect, %{to: ^path}}} = live(conn, ~p"/geofences")
  end

  test "creates an area on its own page, its name in rules following its name", %{conn: conn} do
    server = server_fixture(%{name: "EU #1"})
    {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/geofences")

    assert has_element?(view, "#geofence-test-mode")
    assert has_element?(view, "#geofence-status", "EU #1")

    view |> element("#geofence-new") |> render_click()
    assert_patch(view, ~p"/servers/#{server.id}/geofences/new")

    view
    |> form("#geofence-form", fence: %{name: "Último setor"})
    |> render_change(%{"_target" => ["fence", "name"]})

    assert has_element?(view, ~s(#geofence-form input[name="fence[key]"][value="ultimo-setor"]))

    view
    |> form("#geofence-form",
      fence: %{
        name: "Last sector",
        key: "LastCap",
        action: "punish",
        activation: "rules",
        zone: %{mode: "deny", sectors: ["5"], cells: "e5, F5.7", maps: ["kursk"]}
      }
    )
    |> render_submit()

    assert_patch(view, ~p"/servers/#{server.id}/geofences")
    assert [fence] = Geofences.list_fences(server.id)
    assert fence.key == "lastcap"

    assert %{"maps" => ["kursk"], "zones" => [%{"sectors" => [5], "cells" => ["E5", "F5.7"]}]} =
             fence.boundary

    assert has_element?(view, "#fence-#{fence.id}", "No rule turns it on")

    view |> element("#fence-#{fence.id} button", "Turn on for 30 min") |> render_click()
    assert has_element?(view, "#geofence-event-rows li", "Turned on")
  end

  test "an area shows the rules that turn it on", %{conn: conn} do
    server = server_fixture()
    fence = lastcap(server, %{"activation" => "rules"})

    rule_fixture(%{
      name: "Seeding lastcap",
      server_id: server.id,
      actions: [
        %{
          type: :activate_geofence,
          parameters: %{"geofence" => "lastcap", "duration_minutes" => 30}
        }
      ]
    })

    {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/geofences")

    assert has_element?(view, "#fence-#{fence.id} a", "Seeding lastcap")
    assert has_element?(view, "#fence-#{fence.id}", "Waits for a rule")
  end

  test "an area of several zones is edited as JSON, and bad JSON is shown", %{conn: conn} do
    server = server_fixture()

    {:ok, fence} =
      Geofences.create_fence(server.id, %{
        "key" => "box",
        "name" => "Box",
        "boundary" => %{
          "id" => "box",
          "zones" => [
            %{"id" => "z", "rects" => [[0, 0, 1000, 1000]]},
            %{"id" => "y", "cells" => ["A1"]}
          ]
        }
      })

    {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/geofences")
    view |> element("#fence-#{fence.id} a", "Edit") |> render_click()
    assert_patch(view, ~p"/servers/#{server.id}/geofences/#{fence.id}/edit")

    assert has_element?(view, ~s(textarea[name="fence[boundary_json]"]))

    html =
      view
      |> form("#geofence-form", fence: %{boundary_json: "{oops"})
      |> render_submit()

    assert html =~ "is not valid JSON"
  end

  test "an area that is gone sends back to the list", %{conn: conn} do
    server = server_fixture()
    path = ~p"/servers/#{server.id}/geofences"

    assert {:error, {:live_redirect, %{to: ^path, flash: %{"error" => _}}}} =
             live(conn, ~p"/servers/#{server.id}/geofences/999999/edit")
  end

  test "test mode can be turned off", %{conn: conn} do
    server = server_fixture()
    {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/geofences")

    refute has_element?(view, "#geofence-settings-form")
    view |> element("#geofence-settings-toggle") |> render_click()

    view
    |> form("#geofence-settings-form", settings: %{dry_run: "false", poll_seconds: "3"})
    |> render_submit()

    assert %{dry_run: false, poll_seconds: 3} = Geofences.get_settings(server.id)
    refute has_element?(view, "#geofence-test-mode")
    assert has_element?(view, "#geofence-live-mode")
  end

  test "a ready-made area is created and opened in the editor", %{conn: conn} do
    server = server_fixture()
    {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/geofences")

    view |> element("#geofence-template-tanks_last_sector") |> render_click()

    assert [fence] = Geofences.list_fences(server.id)
    assert fence.roles == ["crewman", "tankcommander"]
    assert_patch(view, ~p"/servers/#{server.id}/geofences/#{fence.id}/edit")
    assert has_element?(view, "#geofence-roles", "Crewman")
  end

  test "the editor saves roles, the score activation, spawns and repeat offenders", %{
    conn: conn
  } do
    server = server_fixture()
    fence = lastcap(server)
    {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/geofences/#{fence.id}/edit")

    view
    |> form("#geofence-form",
      fence: %{
        roles: ["", "crewman"],
        activation: "score",
        teams: "leading",
        action: "punish",
        spawn_inside: "warn"
      }
    )
    |> render_change()

    assert has_element?(view, "#geofence-activation-score input[name='fence[min_lead]']")

    view
    |> form("#geofence-form",
      fence: %{min_lead: "2", repeat_days: "7", repeat_kick_at: "3", repeat_ban_at: "5"}
    )
    |> render_submit()

    assert %{
             roles: ["crewman"],
             activation: "score",
             min_lead: 2,
             teams: "leading",
             spawn_inside: "warn",
             repeat_days: 7,
             repeat_kick_at: 3,
             repeat_ban_at: 5
           } = Geofences.get_fence(server.id, fence.id)
  end

  test "the summary tells what test mode would have done", %{conn: conn} do
    server = server_fixture()
    fence = lastcap(server)

    Geofences.record(fence, "entered", simulated: true, player_id: "p1", player_name: "Ana")
    Geofences.record(fence, "punished", simulated: true, player_id: "p1", player_name: "Ana")

    {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/geofences")

    assert has_element?(view, "#geofence-summary", "Had it been live")
    assert has_element?(view, ~s(#geofence-summary [data-summary="punished"]), "1")
    assert has_element?(view, "#geofence-summary a", "Ana")
  end

  test "the heat map shows where players entered", %{conn: conn} do
    server = server_fixture()
    fence = lastcap(server)

    Geofences.record(fence, "entered",
      simulated: true,
      player_id: "p1",
      layer: "kursk_warfare",
      x: 0,
      y: 80_000
    )

    {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/geofences")
    render_async(view)
    refute has_element?(view, "#geofence-map-canvas [data-heat]")

    view |> element("#geofence-map-heat") |> render_click()
    assert has_element?(view, "#geofence-map-canvas [data-heat] circle")
  end

  describe "with the players not to be shown, the default" do
    test "the live map has the squads, and nobody on the map", %{conn: conn} do
      server = server_fixture()
      {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/live-map")
      render_async(view)

      assert has_element?(view, "#live-map-canvas")
      assert has_element?(view, "#live-map-hidden")
      assert has_element?(view, ~s(#live-map-squads [data-squad-player="Xu"]))
      refute has_element?(view, "#live-map-canvas [data-player]")
      refute has_element?(view, "#live-map-search")
    end

    test "the areas page tells who is in an area, not where", %{conn: conn} do
      server = server_fixture()
      _fence = lastcap(server)
      {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/geofences")
      render_async(view)

      assert has_element?(view, "#geofence-map-canvas")
      assert has_element?(view, "#geofence-map-hidden")
      refute has_element?(view, "#geofence-map-canvas [data-player]")
      refute has_element?(view, "#geofence-map-live")
      assert has_element?(view, "[data-offender]", "Lastcap")
      refute has_element?(view, "[data-offender] .font-mono")
    end
  end

  describe "the live map" do
    setup :show_players

    test "shows every player, by side and squad, linking to them", %{conn: conn} do
      server = server_fixture()
      {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/live-map")
      render_async(view)

      assert has_element?(view, ~s(#live-map-canvas a[href="/players/p1"] [data-player="Ana"]))
      assert has_element?(view, ~s(#live-map-squads [data-squad-player="Xu"]))

      view |> form("#live-map-search", q: "ana") |> render_change()
      assert has_element?(view, "#live-map-canvas circle[style*='warning']")
    end
  end

  describe "the map" do
    setup :show_players

    test "opens on the map the server is playing", %{conn: conn} do
      server = server_fixture()
      {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/geofences")

      render_async(view)

      assert has_element?(view, ~s(#geofence-map-layer option[selected][value="kursk_warfare"]))
      assert has_element?(view, "#geofence-map-current")
      assert has_element?(view, "#geofence-status", "Kursk")
    end

    test "clicks pick cells and sectors, a drag draws a rectangle", %{conn: conn} do
      server = server_fixture()
      {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/geofences/new")
      render_async(view)

      canvas = element(view, "#geofence-editor-map-canvas")
      assert has_element?(view, "#geofence-editor-map-canvas g[data-zone=deny]")

      # E5 is the cell just up and left of the centre.
      view |> element("#geofence-editor-map-tool-cell") |> render_click()
      render_hook(canvas, "map_click", %{"x" => -9_920, "y" => -9_920})
      view |> element("#geofence-editor-map-tool-ninth") |> render_click()
      render_hook(canvas, "map_click", %{"x" => 2_000, "y" => -18_000})

      # A new area is for the Axis, who start at the bottom of Kursk: the
      # bottom row is their sector 1.
      view |> element("#geofence-editor-map-tool-sector") |> render_click()
      render_hook(canvas, "map_click", %{"x" => 0, "y" => 80_000})

      view |> element("#geofence-editor-map-tool-rect") |> render_click()

      render_hook(canvas, "map_rect", %{
        "x0" => 5_000,
        "y0" => 6_000,
        "x1" => -5_000,
        "y1" => -4_000
      })

      render_hook(canvas, "map_rect", %{"x0" => 1, "y0" => 1, "x1" => 1, "y1" => 9})
      assert has_element?(view, "#geofence-marked", "→")
      assert has_element?(view, "#geofence-marked", "Sector 1")

      view
      |> form("#geofence-form", fence: %{name: "Drawn", key: "drawn"})
      |> render_submit()

      assert [fence] = Geofences.list_fences(server.id)

      assert %{"zones" => [%{"cells" => ["E5", "F5.7"], "sectors" => [1, 5], "rects" => [rect]}]} =
               fence.boundary

      assert rect == [-5_000, -4_000, 5_000, 6_000]
    end

    test "players show live, and those in a forbidden area are listed", %{conn: conn} do
      server = server_fixture()
      lastcap(server)

      {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/geofences")
      render_async(view)

      assert has_element?(view, "#geofence-map-canvas g[data-zone=deny]")
      assert has_element?(view, ~s(#geofence-map-canvas [data-player="Ana"]))
      assert has_element?(view, ~s(#geofence-map-canvas [data-player="Xu"]))

      # Sector 5 counted by each side: the bottom row for the Allies, where
      # Ana stands; the Axis' own home for Xu.
      assert has_element?(view, ~s(#geofence-map-live-status [data-offender="Ana"]), "Lastcap")
      refute has_element?(view, ~s(#geofence-map-live-status [data-offender="Xu"]))
    end
  end

  describe "every server" do
    test "shows which server lacks an area, and copies it there", %{conn: conn} do
      eu = server_fixture(%{name: "EU #1"})
      br = server_fixture(%{name: "BR #2"})
      lastcap(eu)

      {:ok, view, _html} = live(conn, ~p"/geofences")

      assert has_element?(view, "#geofence-server-#{eu.id}", "EU #1")
      assert has_element?(view, "#geofence-row-lastcap", "Always on")

      view |> element("#geofence-copy-lastcap-#{br.id}") |> render_click()

      assert [%{key: "lastcap"}] = Geofences.list_fences(br.id)
      refute has_element?(view, "#geofence-copy-lastcap-#{br.id}")
    end

    test "?server= opens that server's page", %{conn: conn} do
      _eu = server_fixture()
      br = server_fixture()
      path = ~p"/servers/#{br.id}/geofences"

      assert {:error, {:live_redirect, %{to: ^path}}} =
               live(conn, ~p"/geofences?#{[server: br.id]}")
    end
  end

  test "without the module the page sends to the marketplace", %{conn: conn} do
    server_fixture(%{features: [:rules]})
    assert {:error, {:redirect, %{to: "/servers"}}} = live(conn, ~p"/geofences")
  end
end
