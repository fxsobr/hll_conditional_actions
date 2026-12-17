defmodule HllConditionalActions.Geofences.Fence do
  @moduledoc """
  A map area on one server, and what happens to players who break it.

    * `key` - what rules call it by (`"lastcap"`), unique on the server
    * `boundary` - a `HllConditionalActions.Geofence.Boundary`, stored as data
    * `activation` - `"always"`, or `"rules"`: only while a rule keeps it on
      (`active_until`, see `HllConditionalActions.Geofences.activate/4`)
    * `teams` - `"both"`, `"allies"` or `"axis"`
    * `action` - `"observe"` (only records), `"warn"` (warns every
      `cooldown_seconds`) or `"punish"` (warns, and kills once
      `grace_seconds` are over)
    * `warning_count` - warnings within the grace, spread over it
    * `cooldown_seconds` - between two kills on the same life
    * `kick_after` - kick after that many kills, if set
    * `reset_after_seconds` - time out of the area that clears the record
    * `tolerance_cm` - benefit of the doubt at the edges
    * `message` - the warning; `{area}`, `{seconds}` and `{cell}` are filled in
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias HllConditionalActions.Geofence.Boundary
  alias HllConditionalActions.Rules.Exemptions

  @activations ~w(always rules)
  @teams ~w(both allies axis)
  @actions ~w(observe warn punish)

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
    embeds_one :exemptions, Exemptions, on_replace: :update

    timestamps(type: :utc_datetime)
  end

  def activations, do: @activations
  def teams, do: @teams
  def actions, do: @actions

  @doc "Builds a changeset for the form; `boundary` may be a map or JSON."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(fence, attrs) do
    {attrs, json_error} = decode_boundary(attrs)

    fence
    |> cast(attrs, [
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
  Whether the area is being enforced at `now`.

      iex> alias HllConditionalActions.Geofences.Fence
      iex> now = ~U[2026-12-17 20:00:00Z]
      iex> {Fence.active?(%Fence{activation: "always"}, now),
      ...>  Fence.active?(%Fence{activation: "rules", active_until: ~U[2026-12-17 20:01:00Z]}, now),
      ...>  Fence.active?(%Fence{activation: "rules", active_until: nil}, now),
      ...>  Fence.active?(%Fence{activation: "always", enabled: false}, now)}
      {true, true, false, false}
  """
  @spec active?(t(), DateTime.t()) :: boolean()
  def active?(%__MODULE__{enabled: false}, _now), do: false
  def active?(%__MODULE__{activation: "always"}, _now), do: true

  def active?(%__MODULE__{active_until: %DateTime{} = until}, now),
    do: DateTime.compare(until, now) == :gt

  def active?(_fence, _now), do: false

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
