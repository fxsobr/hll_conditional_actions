defmodule HllConditionalActionsWeb.GeofenceLiveTest do
  use HllConditionalActionsWeb.ConnCase, async: false

  import HllConditionalActions.Fixtures
  import Phoenix.LiveViewTest

  alias HllConditionalActions.Geofences

  setup %{conn: conn} do
    user = user_fixture()
    conn = conn |> init_test_session(%{}) |> Plug.Conn.put_session(:user_id, user.id)
    %{conn: conn}
  end

  test "creates an area from the simple fields, in test mode", %{conn: conn} do
    server = server_fixture(%{name: "EU #1"})
    {:ok, view, html} = live(conn, ~p"/geofences")

    assert html =~ "EU #1" or has_element?(view, "#geofence-status")
    assert has_element?(view, "#geofence-test-mode")

    view |> element("#geofence-new") |> render_click()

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

    assert [fence] = Geofences.list_fences(server.id)
    assert fence.key == "lastcap"

    assert %{"maps" => ["kursk"], "zones" => [%{"sectors" => [5], "cells" => ["E5", "F5.7"]}]} =
             fence.boundary

    assert has_element?(view, "#fence-#{fence.id}")

    view |> element("#fence-#{fence.id} button", "Turn on for 30 min") |> render_click()
    assert has_element?(view, "#geofence-event-rows tr", "Turned on")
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

    {:ok, view, _html} = live(conn, ~p"/geofences")
    view |> element("#fence-#{fence.id} button", "Edit") |> render_click()

    assert has_element?(view, ~s(textarea[name="fence[boundary_json]"]))

    html =
      view
      |> form("#geofence-form", fence: %{boundary_json: "{oops"})
      |> render_submit()

    assert html =~ "is not valid JSON"
  end

  test "test mode can be turned off", %{conn: conn} do
    server = server_fixture()
    {:ok, view, _html} = live(conn, ~p"/geofences")

    view
    |> form("#geofence-settings-form", settings: %{dry_run: "false", poll_seconds: "3"})
    |> render_submit()

    assert %{dry_run: false, poll_seconds: 3} = Geofences.get_settings(server.id)
    refute has_element?(view, "#geofence-test-mode")
  end

  describe "the map" do
    setup do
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

      :ok
    end

    test "clicks pick cells and sectors, a drag draws a rectangle", %{conn: conn} do
      server = server_fixture()
      {:ok, view, _html} = live(conn, ~p"/geofences")
      view |> element("#geofence-new") |> render_click()

      canvas = element(view, "#geofence-editor-map-canvas")
      assert has_element?(view, "#geofence-editor-map-canvas rect[data-zone=deny]")

      # E5 is the cell just up and left of the centre.
      render_hook(canvas, "map_click", %{"x" => -9_920, "y" => -9_920})
      view |> element("#geofence-editor-map-tool-ninth") |> render_click()
      render_hook(canvas, "map_click", %{"x" => 2_000, "y" => -18_000})

      # The allies start at the top of Kursk: the top row is their sector 1.
      view |> element("#geofence-editor-map-tool-sector") |> render_click()
      render_hook(canvas, "map_click", %{"x" => 0, "y" => -80_000})

      view |> element("#geofence-editor-map-tool-rect") |> render_click()

      render_hook(canvas, "map_rect", %{
        "x0" => 5_000,
        "y0" => 6_000,
        "x1" => -5_000,
        "y1" => -4_000
      })

      render_hook(canvas, "map_rect", %{"x0" => 1, "y0" => 1, "x1" => 1, "y1" => 9})
      assert has_element?(view, "#geofence-rects")

      view
      |> form("#geofence-form", fence: %{name: "Drawn", key: "drawn"})
      |> render_submit()

      assert [fence] = Geofences.list_fences(server.id)

      assert %{"zones" => [%{"cells" => ["E5", "F5.7"], "sectors" => [1, 5], "rects" => [rect]}]} =
               fence.boundary

      assert rect == [-5_000.0, -4_000.0, 5_000.0, 6_000.0]
    end

    test "players show live, and those in a forbidden area stand out", %{conn: conn} do
      server = server_fixture()

      {:ok, _} =
        Geofences.create_fence(server.id, %{
          "key" => "lastcap",
          "name" => "Lastcap",
          "activation" => "always",
          "boundary" => %{"id" => "lastcap", "zones" => [%{"id" => "z", "sectors" => [5]}]}
        })

      {:ok, view, _html} = live(conn, ~p"/geofences")
      assert has_element?(view, "#geofence-map-canvas rect[data-zone=deny]")

      view |> element("#geofence-map-live") |> render_click()
      render_async(view)

      assert has_element?(view, ~s(#geofence-map-canvas [data-player="Ana"]))
      assert has_element?(view, ~s(#geofence-map-canvas [data-player="Xu"]))
      assert has_element?(view, "#geofence-map-live-status", "1 in a forbidden area")
    end
  end

  test "without the module the page sends to the marketplace", %{conn: conn} do
    server_fixture(%{features: [:rules]})
    assert {:error, {:redirect, %{to: "/servers"}}} = live(conn, ~p"/geofences")
  end
end
