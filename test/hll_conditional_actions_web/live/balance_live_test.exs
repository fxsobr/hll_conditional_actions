defmodule HllConditionalActionsWeb.BalanceLiveTest do
  use HllConditionalActionsWeb.ConnCase, async: false

  import HllConditionalActions.Fixtures
  import Phoenix.LiveViewTest
  import Req.Test, only: [set_req_test_to_shared: 1]

  alias HllConditionalActions.Balance
  alias HllConditionalActions.Balance.Plan
  alias HllConditionalActions.Balance.PlayerRating
  alias HllConditionalActions.Repo

  # "Right now" reads CRCON in a background task.
  setup :set_req_test_to_shared

  setup %{conn: conn} do
    Req.Test.stub(HllConditionalActions.Crcon, fn conn ->
      Req.Test.json(conn, %{
        "result" => %{
          "players" => %{
            "a1" => %{"player_id" => "a1", "team" => "allies", "unit_name" => "able"},
            "x1" => %{"player_id" => "x1", "team" => "axis", "unit_name" => "able"}
          }
        },
        "failed" => false,
        "error" => nil
      })
    end)

    user = user_fixture()
    conn = conn |> init_test_session(%{}) |> Plug.Conn.put_session(:user_id, user.id)
    %{conn: conn, user: user}
  end

  test "shows the teams now, every match's plan, and saves the settings", %{conn: conn} do
    server = server_fixture(%{name: "EU #1"})
    Repo.insert!(%PlayerRating{game: "hll", player_id: "a1", rating: 1300, matches: 20})

    players = %{
      "a1" => %{"player_id" => "a1", "name" => "Ana", "team" => "allies", "unit_name" => "able"},
      "x1" => %{"player_id" => "x1", "name" => "Xu", "team" => "axis", "unit_name" => "able"}
    }

    plan = Balance.close_match(server, players, %{"allied_score" => 5, "axis_score" => 0})

    {:ok, view, _html} = live(conn, ~p"/balance")

    assert has_element?(view, "#balance-summary")
    assert has_element?(view, "#plan-#{plan.id}")
    assert render_async(view) =~ "1300"

    view
    |> form("#balance-settings-form", settings: %{trigger_gap: "25", max_moves: "8"})
    |> render_submit()

    assert Balance.get_settings(server.id).trigger_gap == 25
  end

  test "a match far apart without a plan is not called balanced", %{conn: conn} do
    server = server_fixture(%{name: "EU #1"})
    Repo.insert!(%PlayerRating{game: "hll", player_id: "a1", rating: 1300, matches: 20})

    players = %{
      "a1" => %{"player_id" => "a1", "name" => "Ana", "team" => "allies", "unit_name" => "able"},
      "x1" => %{"player_id" => "x1", "name" => "Xu", "team" => "axis", "unit_name" => "able"}
    }

    # The default rule wants a dominant previous match: none here.
    plan = Balance.decide_warmup(server, players, %{})
    assert plan.status == "balanced" and plan.gap >= 35

    {:ok, view, _html} = live(conn, ~p"/balance")

    assert has_element?(view, "#plan-#{plan.id}", "Unbalanced, no plan")
    refute has_element?(view, "#plan-#{plan.id}", "Balanced")
  end

  test "without a server running it, the page sends to the marketplace", %{conn: conn} do
    server_fixture(%{features: [:rules]})
    assert {:error, {:redirect, %{flash: %{"error" => error}}}} = live(conn, ~p"/balance")
    assert error =~ "Team balance"
  end

  test "the simulator compares the rules over the history", %{conn: conn} do
    server_fixture(%{name: "EU #1"})

    {:ok, view, _html} = live(conn, ~p"/balance?tab=simulator")
    render_async(view)

    assert has_element?(view, "#simulator-form")

    view
    |> form("#simulator-form", sim: %{trigger_gap: "50", source: "live"})
    |> render_change()

    render_async(view)
    assert has_element?(view, "#balance-simulator")
  end

  test "the simulator says what the fast stomps have in common", %{conn: conn} do
    server = server_fixture(%{name: "EU #1"})
    now = DateTime.utc_now(:second)

    roster =
      for team <- ["allies", "axis"], i <- 1..32 do
        %{"id" => "#{team}-#{i}", "team" => team, "rating" => 1000, "level" => 80}
        |> Map.merge(%{"name" => "p#{i}", "role" => "rifleman"})
      end

    for i <- 1..24 do
      ended = DateTime.add(now, -i * 2, :hour)
      # Half swept in 20 minutes, half in 60: nothing in the warmup tells.
      minutes = if rem(i, 2) == 0, do: 20, else: 60

      Repo.insert!(%Plan{
        server_id: server.id,
        map: "Foy",
        status: "balanced",
        started_at: DateTime.add(ended, -minutes, :minute),
        ended_at: ended,
        allied_score: 5,
        axis_score: 0,
        roster: roster,
        end_roster: roster
      })
    end

    {:ok, view, _html} = live(conn, ~p"/balance?tab=simulator")
    render_async(view)
    view |> form("#simulator-form", sim: %{source: "live"}) |> render_change()
    render_async(view)

    assert has_element?(view, "#simulator-stomps", "50% were 5-0 in 30 minutes or less")
    assert has_element?(view, "#sim-stomp-rating_gap", "Could be chance")
    assert has_element?(view, "#simulator-stomps-maps", "Foy")
    refute has_element?(view, "#simulator-read")
    # The rules now read the warmup, with the side the map favours.
    assert has_element?(view, "#sim-measure-warmup_map-0", "in use")
  end

  test "the simulator's settings are saved, and the tab opens on them", %{conn: conn} do
    server = server_fixture(%{name: "EU #1"})

    {:ok, view, _html} = live(conn, ~p"/balance?tab=simulator")
    render_async(view)

    view
    |> form("#simulator-form",
      sim: %{stomp_minutes: "30", kills_ratio: "130", source: "live", map_weight: "50"}
    )
    |> render_change()

    view |> element("#simulator-save") |> render_click()

    assert %{"stomp_minutes" => 30, "kills_ratio" => 130, "source" => "live", "map_weight" => 50} =
             Balance.get_settings(server.id).simulator

    {:ok, view, _html} = live(conn, ~p"/balance?tab=simulator")
    render_async(view)

    assert has_element?(view, ~s(#simulator-form input[name="sim[stomp_minutes]"][value="30"]))
    assert has_element?(view, ~s(#simulator-form input[name="sim[map_weight]"][value="50"]))
    # The decision itself is unchanged.
    assert Balance.get_settings(server.id).stomp_minutes == 0
  end

  test "the report shows what stomps and maps cost", %{conn: conn} do
    server_fixture(%{name: "EU #1"})

    {:ok, view, _html} = live(conn, ~p"/balance?tab=report")
    render_async(view)

    assert has_element?(view, "#report-kinds")
    assert has_element?(view, "#report-rare")
    assert has_element?(view, "#report-maps")

    view |> form("#report-form", days: "45") |> render_change()
    render_async(view)
    assert has_element?(view, "#report-maps")
  end

  test "the settings choose the rule and the rest of a moved player", %{conn: conn} do
    server = server_fixture(%{name: "EU #1"})
    {:ok, view, _html} = live(conn, ~p"/balance")

    view
    |> form("#balance-settings-form", settings: %{rule: "either", cooldown_hours: "6"})
    |> render_submit()

    assert %{rule: "either", cooldown_hours: 6} = Balance.get_settings(server.id)
  end

  test "the marketplace offers the module", %{conn: conn} do
    server = server_fixture(%{features: []})
    {:ok, _view, html} = live(conn, ~p"/servers/#{server.id}/marketplace")
    assert html =~ "Team balance"
  end
end
