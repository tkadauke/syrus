module Syrus
  module Plugin
    module Context
      DatabaseContext = Data.define(:caller_context, :consumer, :profiles)
    end
  end
end
