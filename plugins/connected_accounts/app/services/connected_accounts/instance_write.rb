module ConnectedAccounts
  # There is no account row to lock on first connect. MySQL permits multiple
  # NULL owners, so serialize that gap too. SQLite serializes write transactions.
  module InstanceWrite
    class Conflict < StandardError; end

    def self.call(provider, &block)
      Account.connection_pool.with_connection do |connection|
        return Account.transaction(&block) unless connection.adapter_name.downcase.include?("mysql")

        name = connection.quote(Digest::SHA256.hexdigest("connected_accounts:instance:#{provider}"))
        connection.uncached do
          acquired = connection.select_value("SELECT GET_LOCK(#{name}, 5)").to_i == 1
          raise Conflict unless acquired

          begin
            Account.transaction(&block)
          ensure
            connection.select_value("SELECT RELEASE_LOCK(#{name})")
          end
        end
      end
    end
  end
end
