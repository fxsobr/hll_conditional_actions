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
  """

  import Ecto.Query

  alias HllConditionalActions.Geofences.Event
  alias HllConditionalActions.Geofences.Fence
  alias HllConditionalActions.Geofences.Settings
  alias HllConditionalActions.PubSub
  alias HllConditionalActions.Repo

  @registry HllConditionalActions.Runtime.Registry
  @retention_days 14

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
      |> Map.take([
        :key,
        :name,
        :enabled,
        :activation,
        :boundary,
        :teams,
        :action,
        :message,
        :grace_seconds,
        :warning_count,
        :cooldown_seconds,
        :kick_after,
        :reset_after_seconds,
        :tolerance_cm
      ])
      |> Map.put(:exemptions, exemptions_attrs(fence.exemptions))

    create_fence(server_id, attrs)
  end

  defp exemptions_attrs(%{} = exemptions),
    do: exemptions |> Map.from_struct() |> Map.drop([:__meta__, :id])

  defp exemptions_attrs(_none), do: %{}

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
  `:player_name`, `:layer`, `:cell` and `:detail`.
  """
  @spec record(Fence.t(), String.t(), keyword()) :: Event.t()
  def record(%Fence{} = fence, kind, opts)
      when kind in ~w(entered warned punished kicked failed activated deactivated) do
    event =
      Repo.insert!(%Event{
        server_id: fence.server_id,
        geofence_id: fence.id,
        geofence_name: fence.name,
        kind: kind,
        simulated: Keyword.get(opts, :simulated, false),
        player_id: opts[:player_id],
        player_name: opts[:player_name],
        layer: opts[:layer],
        cell: opts[:cell],
        detail: opts[:detail] && String.slice(opts[:detail], 0, 500)
      })

    broadcast(fence.server_id, {:geofence_event, event})
    event
  end

  @doc """
  A server's latest events, newest first. `simulated: true | false` keeps
  only one kind; `limit` defaults to 100.
  """
  @spec list_events(term(), keyword()) :: [Event.t()]
  def list_events(server_id, opts \\ []) do
    Event
    |> where([e], e.server_id == ^server_id)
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
    |> where([e], e.kind in ["warned", "punished", "kicked"])
    |> Repo.aggregate(:count)
  end

  @doc "Deletes events older than #{@retention_days} days; returns how many."
  @spec prune_events(DateTime.t()) :: non_neg_integer()
  def prune_events(now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -@retention_days, :day)
    {deleted, _} = Event |> where([e], e.inserted_at < ^since) |> Repo.delete_all()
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
