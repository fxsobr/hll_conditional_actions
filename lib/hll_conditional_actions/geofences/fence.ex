defmodule HllConditionalActions.Geofences.Fence do
  @moduledoc """
  A map area on one server, and what happens to players who break it.

    * `key` - what rules call it by (`"lastcap"`), unique on the server
    * `boundary` - a `HllConditionalActions.Geofence.Boundary`, stored as data
    * `activation` - `"always"`; `"rules"`: only while a rule keeps it on
      (`active_until`, see `HllConditionalActions.Geofences.activate/4`);
      `"score"`: while one side leads by `min_lead` points or more;
      `"players"`: while the server has fewer than `max_players` players
    * `teams` - `"both"`, `"allies"`, `"axis"` or `"leading"` (the side
      ahead on points; nobody while the score is level)
    * `roles` - only players in these roles break it; empty means everyone
    * `spawn_inside` - a player who spawns inside (a garrison left there):
      `"same"` as anyone else, `"grace"` the grace starts over from the
      spawn, `"warn"` only warned for that life
    * `action` - `"observe"` (only records), `"warn"` (warns every
      `cooldown_seconds`) or `"punish"` (warns, and kills once
      `grace_seconds` are over)
    * `warning_count` - warnings within the grace, spread over it
    * `cooldown_seconds` - between two kills on the same life
    * `kick_after` - kick after that many kills, if set
    * `reset_after_seconds` - time out of the area that clears the record
    * `tolerance_cm` - benefit of the doubt at the edges
    * `message` - the warning; `{area}`, `{seconds}` and `{cell}` are filled in
    * `repeat_days`, `repeat_kick_at`, `repeat_ban_at`, `ban_hours` - repeat
      offenders: counting the times a player broke the server's areas in the
      last `repeat_days`, the `repeat_kick_at`-th time kicks instead of
      killing and the `repeat_ban_at`-th bans for `ban_hours`
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias HllConditionalActions.Geofence.Boundary
  alias HllConditionalActions.Rules.Exemptions

  @activations ~w(always rules score players)
  @teams ~w(both allies axis leading)
  @actions ~w(observe warn punish)
  @spawn_inside ~w(same grace warn)

  @type t :: %__MODULE__{}

  schema "geofences" do
    belongs_to :server, HllConditionalActions.Servers.Server
    field :key, :string
    field :name, :string
    field :enabled, :boolean, default: true
    field :activation, :string, default: "rules"
    field :active_until, :utc_datetime
    field :boundary, :map
    field :teams, :string, default: "both"
    field :action, :string, default: "warn"
    field :message, :string
    field :grace_seconds, :integer, default: 15
    field :warning_count, :integer, default: 1
    field :cooldown_seconds, :integer, default: 30
    field :kick_after, :integer
    field :reset_after_seconds, :integer, default: 120
    field :tolerance_cm, :integer, default: 200
    field :roles, {:array, :string}, default: []
    field :spawn_inside, :string, default: "same"
    field :min_lead, :integer, default: 3
    field :max_players, :integer, default: 40
    field :repeat_days, :integer
    field :repeat_kick_at, :integer
    field :repeat_ban_at, :integer
    field :ban_hours, :integer, default: 24
    embeds_one :exemptions, Exemptions, on_replace: :update

    timestamps(type: :utc_datetime)
  end

  def activations, do: @activations
  def teams, do: @teams
  def actions, do: @actions
  def spawn_inside_options, do: @spawn_inside

  @doc "The fields an area is made of, as a copy or a template takes them."
  def copied_fields do
    [:key, :name, :enabled, :activation, :boundary, :teams, :action, :message] ++
      [:grace_seconds, :warning_count, :cooldown_seconds, :kick_after] ++
      [:reset_after_seconds, :tolerance_cm, :roles, :spawn_inside, :min_lead] ++
      [:max_players, :repeat_days, :repeat_kick_at, :repeat_ban_at, :ban_hours]
  end

  @doc "Builds a changeset for the form; `boundary` may be a map or JSON."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(fence, attrs) do
    {attrs, json_error} = decode_boundary(attrs)

    fence
    |> cast(attrs, copied_fields())
    |> update_change(:roles, fn roles ->
      roles |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq()
    end)
    |> update_change(:key, &(&1 |> String.trim() |> String.downcase()))
    |> validate_required(
      if(json_error,
        do: [:key, :name, :activation, :teams, :action],
        else: [:key, :name, :boundary, :activation, :teams, :action]
      )
    )
    |> validate_format(:key, ~r/^[a-z0-9_-]{1,40}$/,
      message: "use letters, digits, - and _ (up to 40)"
    )
    |> validate_length(:name, max: 80)
    |> validate_length(:message, max: 300)
    |> validate_inclusion(:activation, @activations)
    |> validate_inclusion(:teams, @teams)
    |> validate_inclusion(:action, @actions)
    |> validate_inclusion(:spawn_inside, @spawn_inside)
    |> validate_number(:min_lead, greater_than_or_equal_to: 1, less_than_or_equal_to: 4)
    |> validate_number(:max_players, greater_than_or_equal_to: 2, less_than_or_equal_to: 100)
    |> validate_number(:repeat_days, greater_than_or_equal_to: 1, less_than_or_equal_to: 14)
    |> validate_number(:repeat_kick_at, greater_than_or_equal_to: 2, less_than_or_equal_to: 50)
    |> validate_number(:repeat_ban_at, greater_than_or_equal_to: 2, less_than_or_equal_to: 50)
    |> validate_number(:ban_hours, greater_than_or_equal_to: 1, less_than_or_equal_to: 720)
    |> validate_number(:grace_seconds, greater_than_or_equal_to: 0, less_than_or_equal_to: 600)
    |> validate_number(:warning_count, greater_than_or_equal_to: 1, less_than_or_equal_to: 10)
    |> validate_number(:cooldown_seconds, greater_than_or_equal_to: 5, less_than_or_equal_to: 600)
    |> validate_number(:kick_after, greater_than_or_equal_to: 1, less_than_or_equal_to: 20)
    |> validate_number(:reset_after_seconds,
      greater_than_or_equal_to: 5,
      less_than_or_equal_to: 3600
    )
    |> validate_number(:tolerance_cm, greater_than_or_equal_to: 0, less_than_or_equal_to: 5000)
    |> validate_boundary()
    |> then(&if(json_error, do: add_error(&1, :boundary, json_error), else: &1))
    |> cast_embed(:exemptions)
    |> unique_constraint(:key,
      name: :geofences_server_id_key_index,
      message: "another area already uses this key"
    )
  end

  @doc "The boundary as a struct; nil when what is stored no longer validates."
  @spec boundary(t()) :: Boundary.t() | nil
  def boundary(%__MODULE__{boundary: data}) when is_map(data) do
    case Boundary.cast(data) do
      {:ok, boundary} -> boundary
      {:error, _changeset} -> nil
    end
  end

  def boundary(_fence), do: nil

  @doc """
  Whether the area is being enforced at `now`. Areas that follow the score
  or the player count need `game`, what the server says right now
  (`allied_score`, `axis_score`, `players`); without it they are off.

      iex> alias HllConditionalActions.Geofences.Fence
      iex> now = ~U[2026-12-17 20:00:00Z]
      iex> {Fence.active?(%Fence{activation: "always"}, now),
      ...>  Fence.active?(%Fence{activation: "rules", active_until: ~U[2026-12-17 20:01:00Z]}, now),
      ...>  Fence.active?(%Fence{activation: "rules", active_until: nil}, now),
      ...>  Fence.active?(%Fence{activation: "always", enabled: false}, now)}
      {true, true, false, false}
      iex> game = %{allied_score: 4, axis_score: 1, players: 30}
      iex> {Fence.active?(%Fence{activation: "score", min_lead: 3}, now, game),
      ...>  Fence.active?(%Fence{activation: "score", min_lead: 4}, now, game),
      ...>  Fence.active?(%Fence{activation: "players", max_players: 40}, now, game),
      ...>  Fence.active?(%Fence{activation: "players", max_players: 40}, now)}
      {true, false, true, false}
  """
  @spec active?(t(), DateTime.t(), map() | nil) :: boolean()
  def active?(fence, now, game \\ nil)
  def active?(%__MODULE__{enabled: false}, _now, _game), do: false
  def active?(%__MODULE__{activation: "always"}, _now, _game), do: true

  def active?(%__MODULE__{activation: "score"} = fence, _now, %{} = game) do
    case lead(game) do
      {_side, lead} -> lead >= fence.min_lead
      nil -> false
    end
  end

  def active?(%__MODULE__{activation: "players"} = fence, _now, %{players: players})
      when is_integer(players),
      do: players < fence.max_players

  def active?(%__MODULE__{activation: "rules", active_until: %DateTime{} = until}, now, _game),
    do: DateTime.compare(until, now) == :gt

  def active?(_fence, _now, _game), do: false

  @doc """
  Whether the area turns itself on and off from what happens in the game
  (the score, the player count), so it can only be told live.
  """
  @spec conditional?(t()) :: boolean()
  def conditional?(%__MODULE__{activation: activation}), do: activation in ~w(score players)

  @doc """
  The side ahead on points and by how much, or nil when level or unknown.

      iex> HllConditionalActions.Geofences.Fence.lead(%{allied_score: 1, axis_score: 4})
      {:axis, 3}
      iex> HllConditionalActions.Geofences.Fence.lead(%{allied_score: 2, axis_score: 2})
      nil
  """
  @spec lead(map() | nil) :: {:allies | :axis, pos_integer()} | nil
  def lead(%{allied_score: allied, axis_score: axis})
      when is_integer(allied) and is_integer(axis) do
    cond do
      allied > axis -> {:allies, allied - axis}
      axis > allied -> {:axis, axis - allied}
      true -> nil
    end
  end

  def lead(_game), do: nil

  @doc """
  The warning a player reads.

      iex> alias HllConditionalActions.Geofences.Fence
      iex> Fence.warning(%Fence{name: "Last sector", message: "{area}: leave within {seconds}s ({cell})"}, 15, "E5.7")
      "Last sector: leave within 15s (E5.7)"
  """
  @spec warning(t(), non_neg_integer(), String.t() | nil) :: String.t()
  def warning(%__MODULE__{} = fence, seconds, cell) do
    (fence.message || "{area}")
    |> String.replace("{area}", fence.name || "")
    |> String.replace("{seconds}", to_string(seconds))
    |> String.replace("{cell}", cell || "")
  end

  defp validate_boundary(changeset) do
    case get_change(changeset, :boundary) do
      nil ->
        changeset

      data ->
        case Boundary.cast(data) do
          {:ok, boundary} -> put_change(changeset, :boundary, Boundary.to_map(boundary))
          {:error, invalid} -> add_error(changeset, :boundary, boundary_error(invalid))
        end
    end
  end

  # The form may send the boundary as JSON text.
  defp decode_boundary(attrs) do
    key = if Map.has_key?(attrs, :boundary), do: :boundary, else: "boundary"

    case Map.get(attrs, key) do
      json when is_binary(json) ->
        case Jason.decode(json) do
          {:ok, map} when is_map(map) -> {Map.put(attrs, key, map), nil}
          _other -> {Map.delete(attrs, key), "is not valid JSON"}
        end

      _map_or_nil ->
        {attrs, nil}
    end
  end

  defp boundary_error(changeset) do
    changeset
    |> traverse_errors(fn {message, opts} ->
      Enum.reduce(opts, message, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
    |> flatten_errors()
    |> Enum.join("; ")
  end

  defp flatten_errors(errors, prefix \\ nil) do
    Enum.flat_map(errors, fn
      {field, messages} when is_list(messages) ->
        Enum.flat_map(messages, fn
          message when is_binary(message) -> ["#{label(prefix, field)} #{message}"]
          nested when is_map(nested) -> flatten_errors(nested, label(prefix, field))
        end)

      {field, nested} when is_map(nested) ->
        flatten_errors(nested, label(prefix, field))
    end)
  end

  defp label(nil, field), do: to_string(field)
  defp label(prefix, field), do: "#{prefix}.#{field}"
end
