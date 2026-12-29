# frozen_string_literal: true

module Syrus
  module Plugin
    module Context
      # A zero limit requests only a banner summary for this viewer.
      InvariantContext = Data.define(:user, :limit)
    end
  end
end
