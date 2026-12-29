# Action Cable's channel test stub does not instantiate the application's
# Connection, so provide the credential-fence surface that every production
# channel receives from ApplicationCable::Connection.
class ActionCable::Channel::ConnectionStub
  def credentials_current? = credential_status == :current
  def credential_status = :current
  def with_current_credentials
    yield
    :delivered
  end
  def refuse_for_credentials(status)
    status == :unavailable ? close(reason: "credentials_unavailable", reconnect: true) : close(reason: "unauthorized", reconnect: false)
  end
  def close(reason: nil, reconnect: true); end
end
