defmodule HllConditionalActions.Geofences.Spawns do
  @moduledoc """
  Where each side spawns, read from the players' positions: CRCON does not
  say where the garrisons and outposts are, but a player who was on the
  spawn screen (or dead) and is now on the map has just come out of one.

  `observe/3` takes each reading of the players and returns who spawned
  since the last one. `points/3` gathers the spawns of the last minutes
  into spawn points, by side, within #{4000 / 100} metres of each other:

    * `:hq` - near the edge the side starts from
    * `:garrison` - used by two squads or more, or by a player with no
      squad: anyone on the side can spawn there (an airhead too)
    * `:outpost` - used by one squad only, as only that squad can

  A garrison only one squad has used so far reads as an outpost until a
  second squad spawns on it. A point nobody spawned on for #{600 / 60}
  minutes is dropped: it may have been destroyed.
  """

  alias HllConditionalActions.Geofence.Layer

  # Faster than this between two readings is a respawn, not a run or a drive
  # (a jeep flat out is about 20 m/s). CRCON keeps a dead player where they
  # fell until they spawn, so a respawn is mostly such a jump.
  @max_speed_cm 2_500
  # A spawn screen seen longer ago than this says nothing about now.
  @seen_seconds 120
  @radius_cm 4_000
  @window_seconds 600
  @hq_cm 20_000
  # A point used this recently is drawn solid; older, faded.
  @recent_seconds 180
  @min_spawns 2

  @type spawn :: %{
          at: integer(),
          id: String.t(),
          name: String.t() | nil,
          team: :allies | :axis,
          squad: String.t() | nil,
          x: number(),
          y: number()
        }
  @type point :: %{
          kind: :hq | :garrison | :outpost,
          team: :allies | :axis,
          x: float(),
          y: float(),
          spawns: pos_integer(),
          squads: [String.t()],
          first_at: integer(),
          last_at: integer(),
          recent?: boolean()
        }

  @doc "No player seen yet."
  @spec new() :: map()
  def new, do: %{}

  @doc """
  Takes a reading of the players at `unix` and returns who spawned since the
  previous one: a player seen on the spawn screen (no position) and now on
  the map, or one who moved faster than anyone can run or drive - CRCON
  keeps a dead player where they fell until they spawn somewhere else. A player
  seen for the first time is not counted: they may have been on the map
  all along.

      iex> alias HllConditionalActions.Geofences.Spawns
      iex> screen = %{id: "a", team: :allies, squad: "able", position: {0, 0, 0}}
      iex> {seen, []} = Spawns.observe(Spawns.new(), [screen], 100)
      iex> {seen, [spawn]} = Spawns.observe(seen, [%{screen | position: {500.0, 900.0, 0.0}}], 105)
      iex> {spawn.at, spawn.x, spawn.y, spawn.squad}
      {105, 500.0, 900.0, "able"}
      iex> {_seen, spawns} = Spawns.observe(seen, [%{screen | position: {1500.0, 900.0, 0.0}}], 110)
      iex> spawns
      []
  """
  @spec observe(map(), [map()], integer()) :: {map(), [spawn()]}
  def observe(seen, players, unix) do
    {seen, spawns} =
      Enum.reduce(players, {seen, []}, fn player, {seen, spawns} ->
        now = reading(player)

        spawns =
          if spawned?(Map.get(seen, player[:id]), now, unix),
            do: [new_spawn(player, now, unix) | spawns],
            else: spawns

        {Map.put(seen, player[:id], {unix, now}), spawns}
      end)

    fresh = Map.filter(seen, fn {_id, {at, _place}} -> unix - at <= @seen_seconds end)
    {fresh, Enum.reverse(spawns)}
  end

  defp reading(%{position: {x, y, _z}}) when (x != 0 or y != 0) and is_number(x), do: {x, y}
  defp reading(_unplaced), do: nil

  defp spawned?(_before, nil, _unix), do: false
  defp spawned?(nil, _now, _unix), do: false
  defp spawned?({_at, nil}, _now, _unix), do: true

  defp spawned?({at, {x0, y0}}, {x, y}, unix),
    do: :math.sqrt((x - x0) ** 2 + (y - y0) ** 2) > @max_speed_cm * max(unix - at, 1)

  defp new_spawn(player, {x, y}, unix) do
    %{
      at: unix,
      id: player[:id],
      name: player[:name],
      team: player[:team],
      squad: player[:squad],
      x: x,
      y: y
    }
  end

  @doc "Spawns older than the points read, dropped."
  @spec prune([spawn()], integer()) :: [spawn()]
  def prune(spawns, unix), do: Enum.filter(spawns, &(unix - &1.at <= @window_seconds))

  @doc """
  The spawn points at `unix` from the spawns before it (any order), on
  `layer` (nil when the map is unknown: no HQ is told apart then).

      iex> alias HllConditionalActions.Geofences.Spawns
      iex> s = fn at, squad, x -> %{at: at, id: "p", team: :axis, squad: squad, x: x, y: 0.0} end
      iex> spawns = [s.(10, "able", 0.0), s.(20, "baker", 1000.0), s.(30, "able", 50_000.0), s.(40, "able", 51_000.0), s.(50, "able", 90_000.0)]
      iex> Spawns.points(spawns, nil, 60) |> Enum.map(&{&1.kind, round(&1.x), &1.spawns})
      [{:garrison, 500, 2}, {:outpost, 50500, 2}]
  """
  @spec points([spawn()], Layer.t() | nil, integer()) :: [point()]
  def points(spawns, layer, unix) do
    spawns
    |> Enum.filter(&(&1.at <= unix and unix - &1.at <= @window_seconds and &1.team != nil))
    |> Enum.sort_by(& &1.at)
    |> Enum.reduce([], &gather/2)
    |> Enum.filter(&(&1.spawns >= @min_spawns))
    |> Enum.map(&(&1 |> finish(layer) |> Map.put(:recent?, unix - &1.last_at <= @recent_seconds)))
    |> Enum.sort_by(&{&1.team, &1.x, &1.y})
  end

  defp gather(spawn, clusters) do
    {near, others} =
      Enum.split_with(clusters, fn c ->
        c.team == spawn.team and
          :math.sqrt((c.x - spawn.x) ** 2 + (c.y - spawn.y) ** 2) <= @radius_cm
      end)

    case near do
      [] ->
        [
          %{
            team: spawn.team,
            x: spawn.x * 1.0,
            y: spawn.y * 1.0,
            spawns: 1,
            squads: MapSet.new([spawn.squad]),
            first_at: spawn.at,
            last_at: spawn.at
          }
          | others
        ]

      [c | rest] ->
        n = c.spawns + 1

        joined = %{
          c
          | x: c.x + (spawn.x - c.x) / n,
            y: c.y + (spawn.y - c.y) / n,
            spawns: n,
            squads: MapSet.put(c.squads, spawn.squad),
            last_at: spawn.at
        }

        [joined | rest ++ others]
    end
  end

  defp finish(cluster, layer) do
    squads = cluster.squads |> Enum.filter(&is_binary/1) |> Enum.sort()

    kind =
      cond do
        hq?(cluster, layer) -> :hq
        MapSet.member?(cluster.squads, nil) or length(squads) >= 2 -> :garrison
        true -> :outpost
      end

    %{cluster | squads: squads} |> Map.put(:kind, kind)
  end

  defp hq?(_cluster, nil), do: false

  defp hq?(cluster, %Layer{home: home, side_cm: side}) do
    half = side / 2

    case Map.get(home, cluster.team) do
      :left -> cluster.x <= -half + @hq_cm
      :right -> cluster.x >= half - @hq_cm
      :top -> cluster.y <= -half + @hq_cm
      :bottom -> cluster.y >= half - @hq_cm
      _unknown -> false
    end
  end
end
