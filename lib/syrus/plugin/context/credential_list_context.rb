# frozen_string_literal: true

module Syrus
  module Plugin
    module Context
      # Input core builds when the admin plugin settings UI needs the credentials
      # an operator may pick for a `credential` config entry. `user` is the
      # acting operator; `credential_type` optionally narrows the list. A
      # provider returns an Array of non-secret metadata hashes (id, name,
      # credential_type, scope, description) for active, non-expired credentials.
      CredentialListContext = Data.define(:user, :credential_type) do
        def initialize(user: nil, credential_type: nil)
          super(user:, credential_type:)
        end
      end
    end
  end
end
