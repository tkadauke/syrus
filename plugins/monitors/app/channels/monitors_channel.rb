# Live monitor run progress. With no run_id the channel streams every run
# executing now; with a run_id it streams that run's progress and its step
# results. Any signed-in user may watch, like the JSON API behind the views.
class MonitorsChannel < Syrus::Host::CableChannel
  def subscribed
    # Action Cable resolves a channel by constantizing the identifier, so a
    # disabled plugin's channel is still reachable; the guard has to be here.
    return reject unless ::Monitors.enabled?
    return reject unless current_user

    if params[:run_id].present?
      run_id = params[:run_id].to_i
      return reject unless ::Monitors::Run.exists?(id: run_id)

      stream_from ::Monitors::LiveEvents.run_stream(run_id)
    else
      stream_from ::Monitors::LiveEvents::IN_FLIGHT_STREAM
    end
  end
end
