# frozen_string_literal: true

module Syrus
  module Plugin
    module Context
      # Input core builds when a running deploy step needs the secret behind a
      # credential handle a typed deploy plan named. `run` is the deploy Run, so
      # the provider authorizes and audits the lease as that Run; `handle` is
      # the name or id the operator configured; `url`, when the plan declared
      # one, is the endpoint the deploy sends the secret to. A provider that
      # owns the handle returns the secret string, and one that does not
      # returns nil.
      DeployCredentialContext = Data.define(:run, :handle, :purpose, :url) do
        def initialize(run: nil, handle: nil, purpose: nil, url: nil)
          super(run:, handle:, purpose:, url:)
        end
      end
    end
  end
end
