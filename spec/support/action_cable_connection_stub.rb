# Action Cable's channel test stub does not instantiate the application's
# Connection, so provide the credential-fence surface that every production
# channel receives from ApplicationCable::Connection.
class ActionCable::Channel::ConnectionStub
  def credentials_current? = true
  def with_current_credentials
    yield
    true
  end
  def close(reason: nil, reconnect: true); end
end
