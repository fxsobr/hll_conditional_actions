defmodule HllConditionalActions.Engine.RunnerProgressionTest do
  use HllConditionalActions.DataCase, async: false

  import HllConditionalActions.Fixtures

  alias HllConditionalActions.Balance.Plan
  alias HllConditionalActions.Crcon.Events
  alias HllConditionalActions.Engine.Runner
  alias HllConditionalActions.Progression.PlayerTotal
  alias HllConditionalActions.Repo

  @moduletag :capture_log

  setup do
    Req.Test.stub(HllConditionalActions.Crcon, fn conn ->
      result =
        case conn.request_path do
          "/api/get_detailed_players" ->
            %{"players" => %{"76561190000000001" => player()}, "fail_count" => 0}

          "/api/get_gamestate" ->
            gamestate()

          _action ->
            true
        end

      Req.Test.json(conn, %{"result" => result, "failed" => false, "error" => nil})
    end)

    server = server_fixture()
    pid = start_supervised!({Runner, server: server})
    Ecto.Adapters.SQL.Sandbox.allow(HllConditionalActions.Repo, self(), pid)

    %{server: server, runner: pid}
  end

  defp event(server, action, attrs \\ %{}) do
    Events.from_log(
      log_line(
        Map.merge(
          %{
            "action" => action,
            "player_name_1" => nil,
            "player_id_1" => nil,
            "player_name_2" => nil,
            "player_id_2" => nil,
            "weapon" => nil
          },
          attrs
        )
      ),
      server
    )
  end

  test "a match end counts the match, once even if CRCON repeats it", %{
    server: server,
    runner: pid
  } do
    send(pid, {:crcon_event, event(server, "MATCH ENDED")})
    send(pid, {:crcon_event, event(server, "MATCH ENDED")})
    _ = :sys.get_state(pid)

    assert %PlayerTotal{matches: 1} = Repo.get_by(PlayerTotal, player_id: "76561190000000001")
  end

  # The game state is read as the match ends and can miss the last capture.
  describe "the team balance keeps the score" do
    setup do
      players =
        for {team, n} <- [{"allies", 1}, {"allies", 2}, {"axis", 3}, {"axis", 4}], into: %{} do
          id = "7656119000000000#{n}"
          {id, player(%{"player_id" => id, "team" => team})}
        end

      Req.Test.stub(HllConditionalActions.Crcon, fn conn ->
        result =
          case conn.request_path do
            "/api/get_detailed_players" -> %{"players" => players, "fail_count" => 0}
            "/api/get_gamestate" -> gamestate(%{"allied_score" => 4, "axis_score" => 1})
            _action -> true
          end

        Req.Test.json(conn, %{"result" => result, "failed" => false, "error" => nil})
      end)
    end

    test "that MATCH ENDED tells", %{server: server, runner: pid} do
      line = "MATCH ENDED `FOY Warfare` ALLIED (5 - 0) AXIS"
      send(pid, {:crcon_event, event(server, "MATCH ENDED", %{"message" => line})})
      _ = :sys.get_state(pid)

      assert %Plan{allied_score: 5, axis_score: 0} = Repo.get_by(Plan, server_id: server.id)
    end

    test "of the game state when the line tells none", %{server: server, runner: pid} do
      send(pid, {:crcon_event, event(server, "MATCH ENDED", %{"message" => "MATCH ENDED"})})
      _ = :sys.get_state(pid)

      assert %Plan{allied_score: 4, axis_score: 1} = Repo.get_by(Plan, server_id: server.id)
    end
  end

  # A connect nobody listens for once replaced the runner's state with the
  # return value of the sampling call, and the next event crashed it.
  test "a connect with no rule listening keeps the runner alive", %{server: server, runner: pid} do
    connect =
      event(server, "CONNECTED", %{
        "player_name_1" => "Chris",
        "player_id_1" => "76561190000000001"
      })

    send(pid, {:crcon_event, connect})
    send(pid, {:crcon_event, connect})

    assert %Runner.State{} = :sys.get_state(pid)
  end
end
