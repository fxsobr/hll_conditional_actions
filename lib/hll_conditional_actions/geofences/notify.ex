defmodule HllConditionalActions.Geofences.Notify do
  @moduledoc """
  Tells a Discord channel what the map areas did: every kill, kick and ban,
  through the webhook the server's map area settings name. Simulated ones
  (test mode) only with `notify_simulated`, marked as such.

  Posting runs apart from the watcher, so a slow Discord never holds the
  next reading up; a failure is noted on the webhook's page like any other.
  """

  use Gettext, backend: HllConditionalActionsWeb.Gettext

  alias HllConditionalActions.Discord
  alias HllConditionalActions.Discord.Client
  alias HllConditionalActions.Geofences.Event
  alias HllConditionalActions.Geofences.Settings

  @kinds ~w(punished kicked banned)

  @doc "Posts the event, when the settings ask for it. Returns at once."
  @spec event(Settings.t(), Event.t()) :: :ok
  def event(%Settings{webhook_id: id} = settings, %Event{kind: kind} = event)
      when not is_nil(id) and kind in @kinds do
    if event.simulated and not settings.notify_simulated do
      :ok
    else
      locale = Gettext.get_locale(HllConditionalActionsWeb.Gettext)

      Task.start(fn ->
        Gettext.put_locale(HllConditionalActionsWeb.Gettext, locale)
        post(id, event)
      end)

      :ok
    end
  end

  def event(_settings, _event), do: :ok

  @doc false
  def post(webhook_id, event) do
    with %{} = webhook <- Discord.get_webhook(webhook_id) do
      payload =
        %{
          "content" => text(event),
          "allowed_mentions" => %{"parse" => []},
          "username" => webhook.username,
          "avatar_url" => webhook.avatar_url
        }
        |> Map.reject(fn {_key, value} -> is_nil(value) end)

      case Client.post(webhook.url, payload) do
        {:ok, %Req.Response{status: status}} when status in 200..299 ->
          Discord.record_success(webhook.id)

        {:ok, %Req.Response{status: status}} ->
          Discord.record_failure(webhook.id, "Discord answered with HTTP #{status}")

        {:error, exception} ->
          Discord.record_failure(webhook.id, Exception.message(exception))
      end
    end
  end

  @doc """
  The message for an event.

      iex> alias HllConditionalActions.Geofences.{Event, Notify}
      iex> Notify.text(%Event{kind: "kicked", player_name: "Ana", player_id: "765", geofence_name: "Lastcap", cell: "E5.7", simulated: true})
      "[test mode] Lastcap: Ana (765) kicked at E5.7"
  """
  @spec text(Event.t()) :: String.t()
  def text(%Event{} = event) do
    who = "#{event.player_name} (#{event.player_id})"

    line =
      case event.kind do
        "punished" -> gettext("%{area}: %{player} killed", area: event.geofence_name, player: who)
        "kicked" -> gettext("%{area}: %{player} kicked", area: event.geofence_name, player: who)
        "banned" -> gettext("%{area}: %{player} banned", area: event.geofence_name, player: who)
      end

    line =
      if event.cell, do: gettext("%{line} at %{cell}", line: line, cell: event.cell), else: line

    if event.simulated, do: gettext("[test mode] %{line}", line: line), else: line
  end
end
