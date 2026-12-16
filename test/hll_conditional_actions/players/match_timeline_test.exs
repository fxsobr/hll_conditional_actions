defmodule HllConditionalActions.Players.MatchTimelineTest do
  @moduledoc """
  A finished match is kept with each player's unit history and the score
  history, and the matches read before that are read again for them -
  always against a `Req.Test` stub, never a real CRCON.
  """

  use HllConditionalActions.DataCase, async: true

  import HllConditionalActions.Fixtures

  alias HllConditionalActions.Matches
  alias HllConditionalActions.Players.MatchHistory
  alias HllConditionalActions.Players.MatchImport
  alias HllConditionalActions.Players.MatchStat

  @moduletag :capture_log

  doctest Matches

  defp stub(answer) do
    Req.Test.stub(HllConditionalActions.Crcon, fn conn ->
      case answer do
        :down ->
          Plug.Conn.send_resp(conn, 502, "bad gateway")

        result ->
          Req.Test.json(conn, %{"result" => result, "failed" => false, "error" => nil})
      end
    end)
  end

  defp scoreboard(id) do
    %{
      "id" => id,
      "start" => "2026-12-16T19:40:26+00:00",
      "end" => "2026-12-16T20:01:21+00:00",
      "result" => %{"allied" => 0, "axis" => 5},
      "map" => %{"pretty_name" => "Lake Balaton", "game_mode" => "warfare"},
      "cap_flips" => [
        %{"allied_score" => 2, "axis_score" => 3, "ts" => 339},
        %{"allied_score" => 2, "axis_score" => 2, "ts" => 1}
      ],
      "player_stats" => [
        %{
          "player_id" => "p1",
          "player" => "Papaku",
          "team" => %{"side" => "allies", "confidence" => "strong", "ratio" => 100},
          "kills" => 4,
          "time_seconds" => 938,
          "units" => [
            %{"ts" => 1120, "team" => -111, "squad" => -111, "role" => -111},
            %{"ts" => 121, "team" => 1, "squad" => 3, "role" => 1}
          ]
        }
      ]
    }
  end

  test "a match is kept with the unit and score history" do
    server = server_fixture()
    stub(scoreboard(3685))

    assert :ok = MatchHistory.import_match(server, 3685)

    assert %MatchImport{cap_flips: [%{"ts" => 1, "allied" => 2}, %{"ts" => 339, "axis" => 3}]} =
             Repo.get_by!(MatchImport, server_id: server.id, match_id: "3685")

    assert %MatchStat{team: "allies", units: [%{"ts" => 121, "team" => 1}, %{"ts" => 1120}]} =
             Repo.get_by!(MatchStat, server_id: server.id, match_id: "3685")
  end

  test "matches read before are read again for their timelines" do
    server = server_fixture()
    now = DateTime.utc_now(:second)

    Repo.insert!(%MatchImport{server_id: server.id, match_id: "3685", ended_at: now})

    Repo.insert!(%MatchStat{
      server_id: server.id,
      match_id: "3685",
      player_id: "p1",
      team: "allies",
      unit_name: "dog",
      playtime_seconds: 938,
      inserted_at: now
    })

    stub(scoreboard(3685))
    assert MatchHistory.backfill_timelines(server, 10) == 1

    assert [%MatchStat{units: [_, _]}] = Repo.all(MatchStat)
    assert %MatchImport{cap_flips: [_, _]} = Repo.one!(MatchImport)

    # Done once: nothing left to read again.
    assert MatchHistory.backfill_timelines(server, 10) == 0
  end

  test "a match CRCON no longer has is not asked for again" do
    server = server_fixture()

    Repo.insert!(%MatchImport{
      server_id: server.id,
      match_id: "9",
      ended_at: DateTime.utc_now(:second)
    })

    stub(nil)
    assert MatchHistory.backfill_timelines(server, 10) == 0
    assert %MatchImport{cap_flips: []} = Repo.one!(MatchImport)
  end

  test "when CRCON cannot be reached the backfill waits for next time" do
    server = server_fixture()

    Repo.insert!(%MatchImport{
      server_id: server.id,
      match_id: "9",
      ended_at: DateTime.utc_now(:second)
    })

    stub(:down)
    assert MatchHistory.backfill_timelines(server, 10) == 0
    assert %MatchImport{cap_flips: nil} = Repo.one!(MatchImport)
  end
end
