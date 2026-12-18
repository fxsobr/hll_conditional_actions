defmodule HllConditionalActions.Geofences.ReplayChunk do
  @moduledoc """
  About a minute of a server's match, recorded for the replay: every few
  seconds, where each player on the map stood.

  A frame is `{unix_seconds, players}`, each player `%{id, name, team,
  role, squad, position: {x, y, z}}` as `Geofences.Live` reads them. A
  chunk keeps its players' ids and names, and the roles and squads seen,
  once; each frame then takes nine bytes a player - the player's place in
  those lists, the side, the role and squad, and the position to the metre
  - and the whole is zlib-compressed. A 90-minute match of 100 players is
  a few hundred kilobytes.

  The spawns seen in that minute (`Geofences.Spawns`) are kept beside the
  frames, ten bytes each, for the replay to show the garrisons and
  outposts as they were.
  """

  use Ecto.Schema

  @type frame :: {integer(), [map()]}
  @type t :: %__MODULE__{}

  schema "replay_chunks" do
    belongs_to :server, HllConditionalActions.Servers.Server
    field :layer, :string
    field :started_at, :utc_datetime
    field :ended_at, :utc_datetime
    field :player_ids, {:array, :string}, default: []
    field :names, {:array, :string}, default: []
    field :labels, {:array, :string}, default: []
    field :frames, :binary
    field :spawns, :binary

    timestamps(type: :utc_datetime, updated_at: false)
  end

  @doc """
  The fields of a chunk holding `frames`, oldest first.

      iex> alias HllConditionalActions.Geofences.ReplayChunk
      iex> ana = %{id: "1", name: "Ana", team: :allies, role: "crewman", squad: "able", position: {1234.0, -5678.0, 0.0}}
      iex> xu = %{id: "2", name: "Xu", team: :axis, role: nil, squad: nil, position: {100.0, 200.0, 0.0}}
      iex> fields = ReplayChunk.encode([{1_000, [ana, xu]}, {1_010, [%{ana | position: {1500.0, -5678.0, 0.0}}]}])
      iex> {fields.player_ids, fields.names, fields.labels}
      {["1", "2"], ["Ana", "Xu"], ["crewman", "able"]}
      iex> [{1_000, [a, x]}, {1_010, [a2]}] = ReplayChunk.decode(%ReplayChunk{} |> Map.merge(fields))
      iex> {a.name, a.team, a.role, a.squad, a.position, x.team, x.role, x.position, a2.position}
      {"Ana", :allies, "crewman", "able", {1200, -5700, 0}, :axis, nil, {100, 200, 0}, {1500, -5700, 0}}
  """
  @spec encode([frame()], [map()]) :: map()
  def encode([{first, _players} | _rest] = frames, spawns \\ []) do
    everyone = for({_at, players} <- frames, player <- players, do: player) ++ spawns

    ids = everyone |> Enum.map(& &1.id) |> Enum.uniq()
    # The last name each player had in the chunk.
    names = Map.new(everyone, &{&1.id, &1.name || ""})
    index = ids |> Enum.with_index() |> Map.new()

    labels =
      everyone
      |> Enum.flat_map(&[&1[:role], &1[:squad]])
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.take(255)

    label_index = labels |> Enum.with_index(1) |> Map.new()

    data =
      for {at, players} <- frames, into: <<>> do
        players = Enum.take(players, 65_535)
        head = <<min(at - first, 65_535)::16, length(players)::16>>

        Enum.reduce(players, head, fn player, acc ->
          {x, y, _z} = player.position

          acc <>
            <<Map.fetch!(index, player.id)::16, team_code(player.team)::8,
              Map.get(label_index, player[:role], 0)::8,
              Map.get(label_index, player[:squad], 0)::8, metres(x)::signed-16,
              metres(y)::signed-16>>
        end)
      end

    %{
      started_at: DateTime.from_unix!(first),
      ended_at: frames |> List.last() |> elem(0) |> DateTime.from_unix!(),
      player_ids: ids,
      names: Enum.map(ids, &Map.fetch!(names, &1)),
      labels: labels,
      frames: :zlib.compress(data),
      spawns: encode_spawns(spawns, first, index, label_index)
    }
  end

  defp encode_spawns([], _first, _index, _labels), do: nil

  defp encode_spawns(spawns, first, index, labels) do
    data =
      for spawn <- spawns, at = spawn.at - first, at >= 0, into: <<>> do
        <<min(at, 65_535)::16, Map.fetch!(index, spawn.id)::16, team_code(spawn.team)::8,
          Map.get(labels, spawn[:squad], 0)::8, metres(spawn.x)::signed-16,
          metres(spawn.y)::signed-16>>
      end

    :zlib.compress(data)
  end

  @doc """
  The spawns of a chunk (`Geofences.Spawns.observe/3`), oldest first.

      iex> alias HllConditionalActions.Geofences.ReplayChunk
      iex> ana = %{id: "1", name: "Ana", team: :allies, role: nil, squad: "able", position: {0.0, 0.0, 0.0}}
      iex> spawn = %{at: 1_005, id: "1", name: "Ana", team: :allies, squad: "able", x: 4321.0, y: -100.0}
      iex> chunk = Map.merge(%ReplayChunk{}, ReplayChunk.encode([{1_000, [ana]}], [spawn]))
      iex> [s] = ReplayChunk.decode_spawns(chunk)
      iex> {s.at, s.id, s.name, s.team, s.squad, s.x, s.y}
      {1005, "1", "Ana", :allies, "able", 4300, -100}
      iex> ReplayChunk.decode_spawns(%{chunk | spawns: nil})
      []
  """
  @spec decode_spawns(t()) :: [map()]
  def decode_spawns(%__MODULE__{spawns: nil}), do: []

  def decode_spawns(%__MODULE__{} = chunk) do
    ids = List.to_tuple(chunk.player_ids)
    names = List.to_tuple(chunk.names)
    labels = List.to_tuple([nil | chunk.labels])
    first = DateTime.to_unix(chunk.started_at)

    for <<at::16, i::16, team::8, squad::8, x::signed-16,
          y::signed-16 <-
            :zlib.uncompress(chunk.spawns)>> do
      %{
        at: first + at,
        id: elem(ids, i),
        name: elem(names, i),
        team: team(team),
        squad: elem(labels, squad),
        x: x * 100,
        y: y * 100
      }
    end
  end

  @doc "The frames of a chunk, oldest first."
  @spec decode(t()) :: [frame()]
  def decode(%__MODULE__{} = chunk) do
    ids = List.to_tuple(chunk.player_ids)
    names = List.to_tuple(chunk.names)
    labels = List.to_tuple([nil | chunk.labels])
    first = DateTime.to_unix(chunk.started_at)

    chunk.frames
    |> :zlib.uncompress()
    |> frames(first, {ids, names, labels}, [])
  end

  defp frames(<<>>, _first, _tables, acc), do: Enum.reverse(acc)

  defp frames(<<offset::16, count::16, rest::binary>>, first, tables, acc) do
    size = count * 9
    <<entries::binary-size(^size), rest::binary>> = rest
    players = for <<entry::binary-9 <- entries>>, do: player(entry, tables)
    frames(rest, first, tables, [{first + offset, players} | acc])
  end

  defp player(
         <<i::16, team::8, role::8, squad::8, x::signed-16, y::signed-16>>,
         {ids, names, labels}
       ) do
    %{
      id: elem(ids, i),
      name: elem(names, i),
      team: team(team),
      role: elem(labels, role),
      squad: elem(labels, squad),
      position: {x * 100, y * 100, 0}
    }
  end

  defp team_code(:allies), do: 1
  defp team_code(:axis), do: 2
  defp team_code(_none), do: 0

  defp team(1), do: :allies
  defp team(2), do: :axis
  defp team(_none), do: nil

  # World positions are in centimetres; a metre is enough to replay.
  defp metres(value) when is_number(value),
    do: value |> Kernel./(100) |> round() |> max(-32_768) |> min(32_767)

  defp metres(_value), do: 0
end
