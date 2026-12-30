module MysqlDbBrowser
  module ClientFactory
    def client_factory = ClientOptions.client_factory

    def client_factory=(factory)
      ClientOptions.client_factory = factory
    end
  end
end
