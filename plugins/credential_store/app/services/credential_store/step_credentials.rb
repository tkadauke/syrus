module CredentialStore
  # Leases the credentials a workflow step's command declared (today:
  # `.syrus.yml` `deploy.credentials`) through the broker and hands the step
  # an env for that one command. Contributed through the `:step_environment`
  # `credential_leases` declaration; see Syrus::Plugin::StepEnvironment.
  #
  # Each requirement goes through the same Broker authorization as the CLI
  # wrappers (scope, allowed surface, raw-wrapper opt-in, type, target
  # constraints) and writes the normal lease audit rows. `env` requirements
  # export the payload as the variable; `file_env` requirements write it to a
  # temporary 0600 file that exists only while the block runs and export the
  # file's path.
  class StepCredentials
    DEFAULT_TOOL = "credential.exec".freeze
    DEFAULT_PURPOSE = "workflow step command".freeze
    # Covers the longest step command (deploy: 15 minutes) plus slack; the
    # lease bounds handing the credential out, the command runs afterwards.
    LEASE_TTL = 30.minutes

    class << self
      def with_credentials(requirements:, run:, &block)
        context = Syrus::Host::ToolContext.from_run(run)
        lease_all(Array(requirements), context, {}, [], &block)
      rescue Broker::ExecutionError => e
        # An inner lease failure surfaces through the enclosing lease's block
        # as an ExecutionError; its message already names the credential.
        raise Syrus::Plugin::StepEnvironment::CredentialError, e.message
      end

      private

      def lease_all(remaining, context, env, secrets, &block)
        return block.call(env.dup, secrets.dup) if remaining.empty?

        requirement, *rest = remaining
        lease_one(requirement, context) do |name, value, secret|
          lease_all(rest, context, env.merge(name => value), secrets + secret, &block)
        end
      rescue Broker::NotFound, Broker::Denied, Broker::Ambiguous => e
        raise Syrus::Plugin::StepEnvironment::CredentialError,
              "credential #{requirement.name} (#{requirement.credential}) could not be leased: #{e.message}"
      end

      def lease_one(requirement, context)
        options = {
          context: context,
          credential: requirement.credential,
          type: requirement.type,
          purpose: requirement.purpose || DEFAULT_PURPOSE,
          # Fixed raw-consumer identity: a repository-supplied name must never
          # select a typed consumer and skip the raw-wrapper policy.
          tool_name: DEFAULT_TOOL,
          target: requirement.target,
          expires_in: LEASE_TTL
        }
        if requirement.file_env
          Broker.with_credential_file(**options) do |path, _metadata|
            content = File.binread(path)
            yield requirement.file_env, path, [ content, content.strip ]
          end
        else
          Broker.with_credential_env(**options, env_key: requirement.env) do |env, _metadata|
            value = env.fetch(requirement.env)
            yield requirement.env, value.dup, [ value.dup, value.strip ]
          end
        end
      end
    end
  end
end
