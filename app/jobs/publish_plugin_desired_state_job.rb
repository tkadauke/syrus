class PublishPluginDesiredStateJob < ApplicationJob
  queue_as :control_plane
  retry_on StandardError, wait: :polynomially_longer, attempts: 5

  def perform
    PluginDesiredState::Publisher.publish!(if_needed: true)
  end
end
