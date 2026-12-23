defmodule HllConditionalActions.Geofences do
  @moduledoc """
  Map areas: the `geofence` module of the marketplace.

  An area (`HllConditionalActions.Geofences.Fence`) is a boundary on the map
  and what happens to players who break it. It is enforced always, or only
  while a rule keeps it on (`activate/4`, the rules' "Turn a map area on"
  action) - "nobody past the middle while the server is seeding".

  Each server with the module runs a `HllConditionalActions.Geofences.Watcher`
  that reads the players' positions every few seconds and acts through
  `HllConditionalActions.Geofences.Enforcer`. With `dry_run` on (the default)
  nothing reaches the game: every warning, kill and kick is only recorded,
  as an event marked simulated.

  Changes broadcast `{:geofences_changed, server_id}` and every event
  `{:geofence_event, event}` on `subscribe/1`.

  With `record_replay` on, the watcher also records where every player
  stood every ten seconds (`HllConditionalActions.Geofences.ReplayChunk`),
  kept a week, to replay a match on the map (`replay_sessions/2`,
  `replay/3`).
  """

  import Ecto.Query

  alias HllConditionalActions.Geofences.Event
  alias HllConditionalActions.Geofences.Fence
  alias HllConditionalActions.Geofences.ReplayChunk
  alias HllConditionalActions.Geofences.Settings
  alias HllConditionalActions.PubSub
  alias HllConditionalActions.Repo

  @registry HllConditionalActions.Runtime.Registry
  @retention_days 14
  @replay_days 7
  # Chunks further apart than this, or on another layer, are two sessions.
  @session_gap 180

  @doc """
  Whether the pages may show where the players are during a match:
  `SHOW_PLAYERS_ON_MAP`, off by default, since an admin who is playing could
  pass the other side's positions on. It only changes what is shown: the
  areas are watched and enforced either way.
  """
  @spec show_players?() :: boolean()
  def show_players?,
    do: Application.get_env(:hll_conditional_actions, :show_players_on_map, false)

  # ── PubSub ─────────────────────────────────────────────────────────────────

  @doc "Subscribes the caller to a server's areas, events and status."
  def subscribe(server_id), do: Phoenix.PubSub.subscribe(PubSub, topic(server_id))

  @doc false
  def broadcast(server_id, message),
    do: Phoenix.PubSub.broadcast(PubSub, topic(server_id), message)

  defp topic(server_id), do: "geofences:#{server_id}"

  defp changed(server_id), do: broadcast(server_id, {:geofences_changed, server_id})

  # ── Areas ──────────────────────────────────────────────────────────────────

  @doc "A server's areas, by name."
  @spec list_fences(term()) :: [Fence.t()]
  def list_fences(server_id) do
    Fence |> where([f], f.server_id == ^server_id) |> order_by(:name) |> Repo.all()
  end

  @doc "An area of a server, or nil."
  @spec get_fence(term(), term()) :: Fence.t() | nil
  def get_fence(server_id, id), do: Repo.get_by(Fence, server_id: server_id, id: id)

  @doc "A changeset for the area form."
  @spec change_fence(Fence.t(), map()) :: Ecto.Changeset.t()
  def change_fence(%Fence{} = fence, attrs \\ %{}), do: Fence.changeset(fence, attrs)

  @doc "Creates an area on a server."
  @spec create_fence(term(), map()) :: {:ok, Fence.t()} | {:error, Ecto.Changeset.t()}
  def create_fence(server_id, attrs) do
    %Fence{server_id: server_id}
    |> Fence.changeset(attrs)
    |> Repo.insert()
    |> tap_changed(server_id)
  end

  @doc "Saves an area."
  @spec update_fence(Fence.t(), map()) :: {:ok, Fence.t()} | {:error, Ecto.Changeset.t()}
  def update_fence(%Fence{} = fence, attrs) do
    fence |> Fence.changeset(attrs) |> Repo.update() |> tap_changed(fence.server_id)
  end

  @doc "Deletes an area. Its events stay, with its name."
  @spec delete_fence(Fence.t()) :: {:ok, Fence.t()} | {:error, Ecto.Changeset.t()}
  def delete_fence(%Fence{} = fence), do: fence |> Repo.delete() |> tap_changed(fence.server_id)

  @doc "The areas of several servers, by name."
  @spec list_fences_for_servers([term()]) :: [Fence.t()]
  def list_fences_for_servers(server_ids) do
    Fence |> where([f], f.server_id in ^server_ids) |> order_by(:name) |> Repo.all()
  end

  @doc """
  Copies an area to another server under the same key, switched off until a
  rule turns it on there. Fails like `create_fence/2` when that server
  already has an area with the key.
  """
  @spec copy_fence(Fence.t(), term()) :: {:ok, Fence.t()} | {:error, Ecto.Changeset.t()}
  def copy_fence(%Fence{} = fence, server_id) do
    attrs =
      fence
      |> Map.take(Fence.copied_fields())
      |> Map.put(:exemptions, exemptions_attrs(fence.exemptions))

    create_fence(server_id, attrs)
  end

  defp exemptions_attrs(%{} = exemptions),
    do: exemptions |> Map.from_struct() |> Map.drop([:__meta__, :id])

  defp exemptions_attrs(_none), do: %{}

  # ── Templates ──────────────────────────────────────────────────────────────

  @templates ~w(seeding_last_sector seeding_middle spawn_camping tanks_last_sector)

  @doc "The ready-made areas, by key."
  @spec templates() :: [String.t()]
  def templates, do: @templates

  @doc """
  The attributes of a ready-made area, under the `name` the page gives it
  (in the admin's language). Sectors count from each side's own home, so
  one area serves both sides; all of them hold on Warfare only.

      iex> attrs = HllConditionalActions.Geofences.template("tanks_last_sector", "Tanks")
      iex> {attrs.key, attrs.roles, attrs.activation}
      {"tanks", ["crewman", "tankcommander"], "always"}
  """
  @spec template(String.t(), String.t()) :: map()
  def template(template, name) when template in @templates do
    base = %{
      name: name,
      key: key_from_name(name),
      enabled: true,
      teams: "both",
      action: "punish",
      grace_seconds: 15,
      warning_count: 2,
      cooldown_seconds: 30,
      reset_after_seconds: 120,
      tolerance_cm: 200,
      spawn_inside: "grace"
    }

    Map.merge(base, template_attrs(template))
  end

  defp template_attrs("seeding_last_sector"),
    do: %{activation: "players", max_players: 40, boundary: sectors_boundary("lastsector", [5])}

  defp template_attrs("seeding_middle"),
    do: %{activation: "players", max_players: 40, boundary: sectors_boundary("middle", [4, 5])}

  defp template_attrs("spawn_camping"),
    do: %{
      activation: "score",
      min_lead: 3,
      teams: "leading",
      boundary: sectors_boundary("lastsector", [5])
    }

  defp template_attrs("tanks_last_sector"),
    do: %{
      activation: "always",
      roles: ["crewman", "tankcommander"],
      boundary: sectors_boundary("lastsector", [5])
    }

  defp sectors_boundary(id, sectors),
    do: %{
      "id" => id,
      "game_modes" => ["warfare"],
      "zones" => [%{"id" => "sectors", "mode" => "deny", "sectors" => sectors}]
    }

  @doc """
  Creates a ready-made area on a server. When the key is taken, a number
  is added to it (and to the name).
  """
  @spec create_from_template(term(), String.t(), String.t()) ::
          {:ok, Fence.t()} | {:error, Ecto.Changeset.t()}
  def create_from_template(server_id, template, name) do
    taken = server_id |> list_fences() |> MapSet.new(& &1.key)
    attrs = template(template, name)

    {key, name} =
      Enum.find_value(1..50, {attrs.key, name}, fn
        1 -> if attrs.key not in taken, do: {attrs.key, name}
        n -> if "#{attrs.key}-#{n}" not in taken, do: {"#{attrs.key}-#{n}", "#{name} #{n}"}
      end)

    create_fence(server_id, %{attrs | key: key, name: name})
  end

  # ── Where a player stands ──────────────────────────────────────────────────

  @doc """
  The keys of the server's areas a player breaks where they stand - inside
  an area to keep out of, outside one to stay in - by the areas' drawing
  alone: on or off, whatever side or role they cover. `player` is CRCON's
  (`"team"`, `"world_position"`); `layer_id` the layer being played.
  """
  @spec areas_at(term(), atom(), String.t() | nil, map()) :: [String.t()]
  def areas_at(server_id, game, layer_id, player) do
    with %{} = layer <- HllConditionalActions.Geofence.Maps.layer(game, layer_id),
         team when team in [:allies, :axis] <- team(player["team"]),
         {x, y} <- world_position(player["world_position"]) do
      for fence <- cached_fences(server_id),
          fence.enabled,
          boundary = Fence.boundary(fence),
          boundary != nil,
          HllConditionalActions.Geofence.check(boundary, layer, team, {x, y},
            tolerance_cm: fence.tolerance_cm
          ).state == :prohibited,
          do: fence.key
    else
      _unknown -> []
    end
  end

  defp cached_fences(server_id) do
    HllConditionalActions.Cache.fetch({:geofences, server_id}, :timer.seconds(30), fn ->
      list_fences(server_id)
    end)
  end

  defp team("allies"), do: :allies
  defp team("axis"), do: :axis
  defp team(_other), do: nil

  defp world_position(%{"x" => x, "y" => y})
       when is_number(x) and is_number(y) and (x != 0 or y != 0),
       do: {x, y}

  defp world_position(_other), do: nil

  @doc """
  The rules that turn areas on, by the key their action names, among the
  rules that run on `server` (switched off ones included: the page says
  which state each is in).
  """
  @spec rules_by_key(HllConditionalActions.Servers.Server.t()) :: %{String.t() => [map()]}
  def rules_by_key(server) do
    for rule <- HllConditionalActions.Rules.list_rules_applying_to(server),
        action <- rule.actions,
        action.type == :activate_geofence,
        key = action |> HllConditionalActions.Rules.Action.param(:geofence) |> normalize_key(),
        key != "",
        reduce: %{} do
      acc -> Map.update(acc, key, [rule], &Enum.uniq_by(&1 ++ [rule], fn r -> r.id end))
    end
  end

  defp normalize_key(key), do: key |> to_string() |> String.trim() |> String.downcase()

  @doc """
  A key for rules to name an area by, made from its name.

      iex> HllConditionalActions.Geofences.key_from_name("Último setor dos Aliados")
      "ultimo-setor-dos-aliados"
      iex> HllConditionalActions.Geofences.key_from_name("  ")
      ""
  """
  @spec key_from_name(String.t() | nil) :: String.t()
  def key_from_name(name) do
    (name || "")
    |> String.normalize(:nfd)
    |> String.replace(~r/\p{Mn}/u, "")
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> String.slice(0, 40)
    |> String.trim("-")
  end

  defp tap_changed({:ok, _fence} = result, server_id) do
    HllConditionalActions.Cache.drop(:geofences)
    changed(server_id)
    result
  end

  defp tap_changed(error, _server_id), do: error

  @doc """
  Turns an area that follows the rules on, by its key, for `minutes` from
  `now` (or longer, if it was already on for longer). Renewing an area that
  is on records nothing; turning one on records an `"activated"` event.
  """
  @spec activate(term(), String.t(), pos_integer(), DateTime.t()) ::
          {:ok, Fence.t()} | {:error, :not_found | :always_on}
  def activate(server_id, key, minutes, now \\ DateTime.utc_now()) do
    until = now |> DateTime.add(minutes * 60) |> DateTime.truncate(:second)

    with {:ok, fence} <- fetch_by_key(server_id, key),
         :ok <- follows_rules(fence) do
      was_on? = Fence.active?(fence, now)

      until =
        if was_on? and DateTime.compare(fence.active_until, until) == :gt,
          do: fence.active_until,
          else: until

      fence = fence |> Ecto.Changeset.change(active_until: until) |> Repo.update!()

      unless was_on?,
        do: record(fence, "activated", detail: "until #{Calendar.strftime(until, "%H:%M")} UTC")

      changed(server_id)
      {:ok, fence}
    end
  end

  @doc "Turns an area that follows the rules off, by its key."
  @spec deactivate(term(), String.t(), DateTime.t()) ::
          {:ok, Fence.t()} | {:error, :not_found | :always_on}
  def deactivate(server_id, key, now \\ DateTime.utc_now()) do
    with {:ok, fence} <- fetch_by_key(server_id, key),
         :ok <- follows_rules(fence) do
      was_on? = Fence.active?(fence, now)
      fence = fence |> Ecto.Changeset.change(active_until: nil) |> Repo.update!()
      if was_on?, do: record(fence, "deactivated", [])
      changed(server_id)
      {:ok, fence}
    end
  end

  defp fetch_by_key(server_id, key) when is_binary(key) do
    case Repo.get_by(Fence, server_id: server_id, key: key |> String.trim() |> String.downcase()) do
      nil -> {:error, :not_found}
      fence -> {:ok, fence}
    end
  end

  defp fetch_by_key(_server_id, _key), do: {:error, :not_found}

  defp follows_rules(%Fence{activation: "rules"}), do: :ok
  defp follows_rules(_fence), do: {:error, :always_on}

  # ── Settings ───────────────────────────────────────────────────────────────

  @doc "A server's settings, or the defaults."
  @spec get_settings(term()) :: Settings.t()
  def get_settings(server_id),
    do: Repo.get_by(Settings, server_id: server_id) || %Settings{server_id: server_id}

  @doc "A changeset for the settings form."
  @spec change_settings(Settings.t(), map()) :: Ecto.Changeset.t()
  def change_settings(%Settings{} = settings, attrs \\ %{}),
    do: Settings.changeset(settings, attrs)

  @doc "Saves a server's settings."
  @spec save_settings(Settings.t(), map()) :: {:ok, Settings.t()} | {:error, Ecto.Changeset.t()}
  def save_settings(%Settings{} = settings, attrs) do
    settings
    |> Settings.changeset(attrs)
    |> Repo.insert_or_update()
    |> tap_changed(settings.server_id)
  end

  # ── Events ─────────────────────────────────────────────────────────────────

  @doc """
  Records an event of an area. `opts` may carry `:simulated`, `:player_id`,
  `:player_name`, `:layer`, `:cell`, `:detail`, `:x`, `:y` and `:seconds`.
  """
  @spec record(Fence.t(), String.t(), keyword()) :: Event.t()
  def record(%Fence{} = fence, kind, opts) do
    true = kind in Event.kinds()

    event = %Event{
      server_id: fence.server_id,
      geofence_id: fence.id,
      geofence_name: fence.name,
      kind: kind,
      simulated: Keyword.get(opts, :simulated, false),
      player_id: opts[:player_id],
      player_name: opts[:player_name],
      layer: opts[:layer],
      cell: opts[:cell],
      detail: opts[:detail] && String.slice(opts[:detail], 0, 500),
      x: opts[:x] && opts[:x] / 1,
      y: opts[:y] && opts[:y] / 1,
      seconds: opts[:seconds]
    }

    # An area deleted while a player was still in it: the event keeps its
    # name, as its other events do.
    event =
      case event
           |> Ecto.Changeset.change()
           |> Ecto.Changeset.foreign_key_constraint(:geofence_id)
           |> Repo.insert() do
        {:ok, event} -> event
        {:error, _gone} -> Repo.insert!(%{event | geofence_id: nil})
      end

    broadcast(fence.server_id, {:geofence_event, event})
    event
  end

  @doc """
  A server's latest events, newest first. `simulated: true | false` keeps
  only one kind; `limit` defaults to 100. The `"left"` events that close
  each episode are not listed.
  """
  @spec list_events(term(), keyword()) :: [Event.t()]
  def list_events(server_id, opts \\ []) do
    Event
    |> where([e], e.server_id == ^server_id and e.kind != "left")
    |> filter_simulated(Keyword.get(opts, :simulated))
    |> order_by(desc: :inserted_at, desc: :id)
    |> limit(^Keyword.get(opts, :limit, 100))
    |> Repo.all()
  end

  defp filter_simulated(query, nil), do: query
  defp filter_simulated(query, simulated), do: where(query, [e], e.simulated == ^simulated)

  @doc "How many events a server recorded since a moment."
  @spec count_events(term(), DateTime.t()) :: non_neg_integer()
  def count_events(server_id, since) do
    Event
    |> where([e], e.server_id == ^server_id and e.inserted_at > ^since)
    |> where([e], e.kind in ["warned", "punished", "kicked", "banned"])
    |> Repo.aggregate(:count)
  end

  @doc """
  When each player broke the server's areas over the last
  #{@retention_days} days (the events kept): player id => moments, newest
  first. `simulated` picks the test mode's entries or the real ones.
  """
  @spec offenses(term(), boolean(), DateTime.t()) :: %{String.t() => [DateTime.t()]}
  def offenses(server_id, simulated, now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -@retention_days, :day)

    Event
    |> where([e], e.server_id == ^server_id and e.kind == "entered")
    |> where([e], e.simulated == ^simulated and e.inserted_at > ^since)
    |> where([e], not is_nil(e.player_id))
    |> order_by(desc: :inserted_at)
    |> select([e], {e.player_id, e.inserted_at})
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  What the areas did, or would have done, since a moment: how many of each
  kind (`"entered"`, `"warned"`, ...), how many players, and the players
  who entered most (`top`, up to `limit`).
  """
  @spec summary(term(), DateTime.t(), keyword()) :: map()
  def summary(server_id, since, opts \\ []) do
    base =
      Event
      |> where([e], e.server_id == ^server_id and e.inserted_at > ^since)
      |> filter_simulated(Keyword.get(opts, :simulated))

    counts =
      base
      |> group_by([e], e.kind)
      |> select([e], {e.kind, count(e.id)})
      |> Repo.all()
      |> Map.new()

    players =
      base
      |> where([e], e.kind == "entered" and not is_nil(e.player_id))
      |> select([e], count(e.player_id, :distinct))
      |> Repo.one()

    top =
      base
      |> where([e], e.kind == "entered" and not is_nil(e.player_id))
      |> group_by([e], e.player_id)
      |> select([e], %{player_id: e.player_id, name: max(e.player_name), entries: count(e.id)})
      |> order_by([e], desc: count(e.id))
      |> limit(^Keyword.get(opts, :limit, 3))
      |> Repo.all()

    %{counts: counts, players: players || 0, top: top}
  end

  @doc """
  Where players entered the areas on a map since a moment: `{x, y}` in game
  centimetres, for the heat map. `map` is the layer's map (`"kursk"`); the
  layers of that map in any mode count.
  """
  @spec entry_points(term(), String.t(), DateTime.t(), pos_integer()) :: [{float(), float()}]
  def entry_points(server_id, map, since, limit \\ 2_000) do
    Event
    |> where([e], e.server_id == ^server_id and e.kind == "entered")
    |> where([e], e.inserted_at > ^since and not is_nil(e.x) and not is_nil(e.y))
    |> where([e], like(e.layer, ^"#{map}%"))
    |> order_by(desc: :inserted_at)
    |> limit(^limit)
    |> select([e], {e.x, e.y})
    |> Repo.all()
  end

  @doc """
  How long a player spent in the areas over the events kept, on every
  server: `%{seconds, episodes, areas: [%{name, seconds, episodes}]}`.
  Real episodes only, unless `simulated: true`.
  """
  @spec player_time(String.t(), keyword()) :: map()
  def player_time(player_id, opts \\ []) do
    rows =
      Event
      |> where([e], e.player_id == ^player_id and e.kind == "left")
      |> where([e], e.simulated == ^Keyword.get(opts, :simulated, false))
      |> group_by([e], e.geofence_name)
      |> select([e], %{name: e.geofence_name, seconds: sum(e.seconds), episodes: count(e.id)})
      |> Repo.all()
      |> Enum.sort_by(& &1.seconds, :desc)

    %{
      seconds: rows |> Enum.map(&(&1.seconds || 0)) |> Enum.sum(),
      episodes: rows |> Enum.map(& &1.episodes) |> Enum.sum(),
      areas: rows
    }
  end

  @doc """
  Seconds each player spent in the areas of a server between two moments
  (a match): player id => seconds. Test mode episodes count when the server
  was in test mode, as `simulated` says.
  """
  @spec time_between(term(), DateTime.t(), DateTime.t(), keyword()) :: %{String.t() => integer()}
  def time_between(server_id, from, to, opts \\ []) do
    Event
    |> where([e], e.server_id == ^server_id and e.kind == "left")
    |> where([e], e.inserted_at >= ^from and e.inserted_at <= ^to)
    |> filter_simulated(Keyword.get(opts, :simulated))
    |> where([e], not is_nil(e.player_id))
    |> group_by([e], e.player_id)
    |> select([e], {e.player_id, sum(e.seconds)})
    |> Repo.all()
    |> Map.new(fn {id, seconds} -> {id, seconds || 0} end)
  end

  @doc "Deletes events older than #{@retention_days} days; returns how many."
  @spec prune_events(DateTime.t()) :: non_neg_integer()
  def prune_events(now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -@retention_days, :day)
    {deleted, _} = Event |> where([e], e.inserted_at < ^since) |> Repo.delete_all()
    deleted
  end

  # ── Replay ─────────────────────────────────────────────────────────────────

  @doc """
  Records frames of a server's match on a layer, with the spawns seen
  meanwhile (`ReplayChunk`).
  """
  @spec save_replay(term(), String.t(), [ReplayChunk.frame()], [map()]) ::
          {:ok, ReplayChunk.t()} | {:error, Ecto.Changeset.t()} | :empty
  def save_replay(server_id, layer, frames, spawns \\ [])
  def save_replay(_server_id, _layer, [], _spawns), do: :empty

  def save_replay(server_id, layer, frames, spawns) do
    fields = ReplayChunk.encode(frames, spawns)

    %ReplayChunk{server_id: server_id, layer: layer}
    |> Ecto.Changeset.change(fields)
    |> Repo.insert()
  end

  @doc """
  What can be replayed on a server over the last #{@replay_days} days:
  each stretch recorded on one layer, `%{layer, from, to}`, newest first.
  """
  @spec replay_sessions(term(), DateTime.t()) :: [map()]
  def replay_sessions(server_id, now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -@replay_days, :day)

    ReplayChunk
    |> where([c], c.server_id == ^server_id and c.started_at > ^since)
    |> order_by(asc: :started_at)
    |> select([c], {c.layer, c.started_at, c.ended_at})
    |> Repo.all()
    |> sessions()
    |> Enum.reverse()
  end

  @doc """
  The sessions that may be watched: all of them, or without the one still
  being recorded while the players are not to be shown (`show_players?/0`).
  """
  @spec watchable_sessions([map()], DateTime.t()) :: [map()]
  def watchable_sessions(sessions, now \\ DateTime.utc_now()) do
    case hidden_since(sessions, now) do
      nil -> sessions
      since -> Enum.filter(sessions, &DateTime.before?(&1.from, since))
    end
  end

  @doc """
  From when on the replay is not to be shown: the start of the session still
  being recorded, or nil when everything may be.
  """
  @spec hidden_since([map()], DateTime.t()) :: DateTime.t() | nil
  def hidden_since(sessions, now \\ DateTime.utc_now()) do
    recording = Enum.find(sessions, &(DateTime.diff(now, &1.to) <= @session_gap))
    if recording && not show_players?(), do: recording.from
  end

  @doc """
  Chunks in time order made sessions: a new one at another layer or after
  a gap of more than #{@session_gap} seconds.

      iex> alias HllConditionalActions.Geofences
      iex> t = &DateTime.from_unix!/1
      iex> Geofences.sessions([{"foy", t.(0), t.(60)}, {"foy", t.(70), t.(130)}, {"foy", t.(1000), t.(1060)}, {"kursk", t.(1070), t.(1130)}])
      ...> |> Enum.map(&{&1.layer, DateTime.to_unix(&1.from), DateTime.to_unix(&1.to)})
      [{"foy", 0, 130}, {"foy", 1000, 1060}, {"kursk", 1070, 1130}]
  """
  @spec sessions([{String.t(), DateTime.t(), DateTime.t()}]) :: [map()]
  def sessions(chunks) do
    chunks
    |> Enum.reduce([], fn
      {layer, from, to}, [%{layer: layer, to: last} = session | rest] ->
        if DateTime.diff(from, last) <= @session_gap,
          do: [%{session | to: Enum.max([last, to], DateTime)} | rest],
          else: [%{layer: layer, from: from, to: to}, session | rest]

      {layer, from, to}, acc ->
        [%{layer: layer, from: from, to: to} | acc]
    end)
    |> Enum.reverse()
  end

  @doc """
  The recorded frames of a server between two moments, on the layer most
  of them were on: `%{layer, frames, spawns}`, or nil when nothing was
  recorded.
  """
  @spec replay(term(), DateTime.t(), DateTime.t()) :: map() | nil
  def replay(server_id, from, to) do
    chunks =
      ReplayChunk
      |> where([c], c.server_id == ^server_id)
      |> where([c], c.started_at <= ^to and c.ended_at >= ^from)
      |> order_by(asc: :started_at)
      |> Repo.all()

    {first, last} = {DateTime.to_unix(from), DateTime.to_unix(to)}

    frames =
      for chunk <- chunks,
          {at, _players} = frame <- ReplayChunk.decode(chunk),
          at >= first and at <= last,
          do: {chunk.layer, frame}

    case frames do
      [] ->
        nil

      frames ->
        {layer, _count} =
          frames |> Enum.frequencies_by(&elem(&1, 0)) |> Enum.max_by(&elem(&1, 1))

        spawns =
          for chunk <- chunks,
              chunk.layer == layer,
              spawn <- ReplayChunk.decode_spawns(chunk),
              spawn.at >= first and spawn.at <= last,
              do: spawn

        %{layer: layer, frames: for({^layer, frame} <- frames, do: frame), spawns: spawns}
    end
  end

  @doc "Whether anything was recorded for a server between two moments."
  @spec replay?(term(), DateTime.t(), DateTime.t()) :: boolean()
  def replay?(server_id, from, to) do
    ReplayChunk
    |> where([c], c.server_id == ^server_id)
    |> where([c], c.started_at <= ^to and c.ended_at >= ^from)
    |> Repo.exists?()
  end

  @doc """
  The events of a server between two moments that the replay marks on the
  map, oldest first.
  """
  @spec events_between(term(), DateTime.t(), DateTime.t()) :: [Event.t()]
  def events_between(server_id, from, to) do
    Event
    |> where([e], e.server_id == ^server_id and e.kind != "left")
    |> where([e], e.inserted_at >= ^from and e.inserted_at <= ^to)
    |> order_by(asc: :inserted_at, asc: :id)
    |> limit(500)
    |> Repo.all()
  end

  @doc "Deletes the replay older than #{@replay_days} days; returns how many chunks."
  @spec prune_replays(DateTime.t()) :: non_neg_integer()
  def prune_replays(now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -@replay_days, :day)
    {deleted, _} = ReplayChunk |> where([c], c.ended_at < ^since) |> Repo.delete_all()
    deleted
  end

  # ── Runtime ────────────────────────────────────────────────────────────────

  @doc """
  What a server's watcher is doing, or nil when it is not running (the
  module is not installed, the server is off, or the engine is disabled).
  """
  @spec status(term()) :: map() | nil
  def status(server_id) do
    case Registry.lookup(@registry, {:geofence, server_id}) do
      [{pid, _value}] -> GenServer.call(pid, :status, 2_000)
      [] -> nil
    end
  catch
    :exit, _reason -> nil
  end
end
