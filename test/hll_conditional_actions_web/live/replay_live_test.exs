defmodule HllConditionalActionsWeb.ReplayLiveTest do
  use HllConditionalActionsWeb.ConnCase, async: true

  import Ecto.Query
  import HllConditionalActions.Fixtures
  import Phoenix.LiveViewTest

  alias HllConditionalActions.Geofences

  setup %{conn: conn} do
    user = user_fixture()
    conn = conn |> init_test_session(%{}) |> Plug.Conn.put_session(:user_id, user.id)
    server = server_fixture()
    t0 = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.truncate(:second)

    # Ana walks north for two minutes; Xu stays put.
    for minute <- 0..1 do
      frames =
        for s <- 0..50//10 do
          at = DateTime.to_unix(t0) + minute * 60 + s
          y = 80_000.0 - (minute * 60 + s) * 100

          {at,
           [
             %{
               id: "p1",
               name: "Ana",
               team: :allies,
               role: "crewman",
               squad: "able",
               position: {0.0, y, 0.0}
             },
             %{
               id: "p2",
               name: "Xu",
               team: :axis,
               role: nil,
               squad: nil,
               position: {5000.0, 0.0, 0.0}
             }
           ]}
        end

      # In the first minute, two squads of axis spawn on one point: a garrison.
      spawns =
        for {squad, s} <- [{"able", 5}, {"baker", 15}], minute == 0 do
          %{
            at: DateTime.to_unix(t0) + s,
            id: "p2",
            name: "Xu",
            team: :axis,
            squad: squad,
            x: 5000.0,
            y: 0.0
          }
        end

      {:ok, _} = Geofences.save_replay(server.id, "kursk_warfare", frames, spawns)
    end

    %{conn: conn, server: server, t0: t0}
  end

  defp stretch(server, t0, extra \\ []) do
    query = [from: DateTime.to_unix(t0), to: DateTime.to_unix(t0) + 110] ++ extra
    ~p"/servers/#{server.id}/replay?#{query}"
  end

  test "lists what was recorded, and says when recording is off", %{conn: conn, server: server} do
    {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/replay")

    assert has_element?(view, "#replay-off")
    assert has_element?(view, "#replay-session-0", "Kursk")

    view |> element("#replay-session-0") |> render_click()
    render_async(view)
    assert has_element?(view, ~s(#replay-canvas [data-player="Ana"]))
  end

  test "plays, jumps and follows a player", %{conn: conn, server: server, t0: t0} do
    {:ok, _} = Geofences.save_settings(Geofences.get_settings(server.id), %{record_replay: true})
    {:ok, view, _html} = live(conn, stretch(server, t0))
    render_async(view)

    refute has_element?(view, "#replay-off")
    assert has_element?(view, "#replay-clock", "0:00 / 1:50")
    assert has_element?(view, ~s(#replay-players [data-replay-player="Xu"]))
    # Nobody has spawned yet.
    refute has_element?(view, "#replay-canvas [data-spawn]")
    # Ana is drawn with the crewman's icon; Xu, with no role, as a dot.
    assert has_element?(view, ~s(#replay-canvas [data-player="Ana"][data-role="crewman"] image))
    refute has_element?(view, ~s(#replay-canvas [data-player="Xu"] image))

    view |> element("#replay-play") |> render_click()
    assert has_element?(view, "#replay-play", "Pause")

    # At 60x, half a second of play is thirty seconds of the match.
    view |> element("#replay-speed-60") |> render_click()
    send(view.pid, :tick)
    assert has_element?(view, "#replay-clock", "0:30 / 1:50")

    view |> element("#replay-forward") |> render_click()
    assert has_element?(view, "#replay-clock", "1:30 / 1:50")
    # By then the axis garrison is read from the spawns.
    assert has_element?(view, ~s(#replay-canvas [data-spawn="garrison"][data-team="axis"]))

    view |> form("#replay-seek", t: DateTime.to_unix(t0) + 100) |> render_change()
    assert has_element?(view, "#replay-clock", "1:40 / 1:50")

    view |> element(~s(#replay-players [data-replay-player="Ana"])) |> render_click()
    assert_patch(view)
    assert has_element?(view, "#replay-canvas [data-trail]")
    assert has_element?(view, "#replay-clock", "1:40 / 1:50")
  end

  test "the map area events are listed and marked", %{conn: conn, server: server, t0: t0} do
    {:ok, fence} =
      Geofences.create_fence(server.id, %{
        "key" => "lastcap",
        "name" => "Lastcap",
        "activation" => "always",
        "boundary" => %{"id" => "lastcap", "zones" => [%{"id" => "z", "sectors" => [5]}]}
      })

    event =
      Geofences.record(fence, "punished",
        simulated: true,
        player_id: "p1",
        player_name: "Ana",
        x: 0,
        y: 75_000
      )

    at = DateTime.add(t0, 50)

    {1, _} =
      HllConditionalActions.Repo.update_all(
        from(e in Geofences.Event, where: e.id == ^event.id),
        set: [inserted_at: at]
      )

    {:ok, view, _html} = live(conn, stretch(server, t0))
    render_async(view)

    assert has_element?(view, ~s(#replay-events [data-event="punished"]), "Ana")
    refute has_element?(view, "#replay-canvas [data-mark]")

    view |> element(~s(#replay-events [data-event="punished"])) |> render_click()
    view |> form("#replay-seek", t: DateTime.to_unix(at) + 5) |> render_change()
    assert has_element?(view, "#replay-canvas [data-mark]")
  end

  test "a moment finds its match; a moment with nothing says so", %{
    conn: conn,
    server: server,
    t0: t0
  } do
    {:ok, view, _html} =
      live(conn, ~p"/servers/#{server.id}/replay?#{[at: DateTime.to_unix(t0) + 60]}")

    render_async(view)
    assert has_element?(view, "#replay-clock", "1:00 / 1:50")

    {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/replay?#{[at: 1_000]}")
    assert has_element?(view, "#replay-missing")
  end

  test "the match being played is not shown until it ends", %{conn: conn, server: server, t0: t0} do
    now = DateTime.utc_now() |> DateTime.to_unix()

    ana = %{
      id: "p1",
      name: "Ana",
      team: :allies,
      role: nil,
      squad: nil,
      position: {0.0, 1.0, 0.0}
    }

    frames = for ago <- 60..10//-10, do: {now - ago, [ana]}
    {:ok, _} = Geofences.save_replay(server.id, "kursk_warfare", frames, [])

    {:ok, view, _html} = live(conn, ~p"/servers/#{server.id}/replay")
    assert has_element?(view, "#replay-in-progress")
    assert has_element?(view, "#replay-session-0")
    refute has_element?(view, "#replay-session-1")

    # Nor by its address, alone or behind a match that ended.
    {:ok, view, _html} =
      live(conn, ~p"/servers/#{server.id}/replay?#{[from: now - 70, to: now]}")

    render_async(view)
    assert has_element?(view, "#replay-missing")

    {:ok, view, _html} =
      live(conn, ~p"/servers/#{server.id}/replay?#{[from: DateTime.to_unix(t0), to: now]}")

    render_async(view)
    assert has_element?(view, "#replay-clock", "0:00 / 1:50")
  end

  test "the module's frame search finds the frame at or before a moment" do
    times = {10, 20, 30}
    alias HllConditionalActionsWeb.ReplayLive

    assert Enum.map([5, 10, 19, 20, 29, 30, 99], &ReplayLive.frame_index(times, &1)) ==
             [0, 0, 0, 1, 1, 2, 2]
  end
end
