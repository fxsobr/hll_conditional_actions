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

  test "an area with rectangles is edited as JSON, and bad JSON is shown", %{conn: conn} do
    server = server_fixture()

    {:ok, fence} =
      Geofences.create_fence(server.id, %{
        "key" => "box",
        "name" => "Box",
        "boundary" => %{
          "id" => "box",
          "zones" => [%{"id" => "z", "rects" => [[0, 0, 1000, 1000]]}]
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

  test "without the module the page sends to the marketplace", %{conn: conn} do
    server_fixture(%{features: [:rules]})
    assert {:error, {:redirect, %{to: "/servers"}}} = live(conn, ~p"/geofences")
  end
end
