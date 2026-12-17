defmodule HllConditionalActions.Workers.PruneGeofenceEvents do
  @moduledoc """
  Deletes map area events older than two weeks. Runs daily from the Oban
  cron.
  """

  use Oban.Worker, queue: :maintenance, max_attempts: 3

  require Logger

  alias HllConditionalActions.Geofences

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    deleted = Geofences.prune_events()
    if deleted > 0, do: Logger.info("[workers] pruned #{deleted} map area events")
    :ok
  end
end
