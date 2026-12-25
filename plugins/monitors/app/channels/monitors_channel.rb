# Live run progress for the Monitors UI: every broadcast of the run stream.
# Any signed-in user who can open the Monitors pages may subscribe.
class MonitorsChannel < Syrus::Host::CableChannel
  def subscribed
    # Action Cable resolves a channel by constantizing the identifier, so a
    # disabled plugin's channel is still reachable; the guard has to be here.
    return reject unless ::Monitors.enabled?
    return reject unless current_user

    stream_from ::Monitors::RunBroadcaster::STREAM
  end
end
