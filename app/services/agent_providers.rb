module AgentProviders
  # A provider that knows why it is unavailable says so with `problem_code:`
  # (see FailureProblems::Provider for the codes it may name); everything else
  # stays an undeclared configuration failure.
  class ConfigurationError < StandardError
    attr_reader :problem_code, :evidence

    def initialize(message = nil, problem_code: nil, evidence: {})
      super(message)
      @problem_code = problem_code&.to_s.presence
      @evidence = evidence.to_h
    end

    def declared_problem
      FailureProblems::Provider.for_code(problem_code, evidence) if problem_code
    end
  end

  def self.providers
    Syrus::Plugin::ServiceProvider.providers(:agent_provider)
  end

  def self.provider_keys
    providers.map(&:provider_key)
  end

  def self.providers
    Syrus::Plugin::ServiceProvider.providers(:agent_provider)
  end

  def self.provider_keys
    providers.map(&:provider_key)
  end

  def self.providers
    Syrus::Plugin::ServiceProvider.providers(:agent_provider)
  end

  def self.provider_keys
    providers.map(&:provider_key)
  end

  def self.providers
    Syrus::Plugin::ServiceProvider.providers(:agent_provider)
  end

  def self.provider_keys
    providers.map(&:provider_key)
  end

  def self.providers
    Syrus::Plugin::ServiceProvider.providers(:agent_provider)
  end

  def self.provider_keys
    providers.map(&:provider_key)
  end

  def self.providers
    Syrus::Plugin::ServiceProvider.providers(:agent_provider)
  end

  def self.provider_keys
    providers.map(&:provider_key)
  end

  def self.providers
    Syrus::Plugin::ServiceProvider.providers(:agent_provider)
  end

  def self.provider_keys
    providers.map(&:provider_key)
  end

  def self.providers
    Syrus::Plugin::ServiceProvider.providers(:agent_provider)
  end

  def self.provider_keys
    providers.map(&:provider_key)
  end

  def self.for(provider)
    klass = PerformanceLogging.phase("agent_providers.lookup", provider: provider) do
      providers
        .find do |p|
          Syrus::PluginInvocation.value(Syrus::PluginInvocation.call(
            extension_point: :agent_provider, provider: p, operation: :provider_key, on_decline: false
          ) do
            p.provider_key == provider.to_s
          end)
        end
    end
    unless klass
      raise ConfigurationError, "Unknown agent provider: #{provider.inspect}"
    end

    klass
  end

  # Runs a one-shot agent invocation without workflow context. Callers may
  # supply a bounded MCP surface explicitly (for example, contract evals).
  # scope names the tmpdir prefix and the Codex agent_home sub-path.
  def self.run_one_shot(provider:, user:, runner:, scope:, prompt:, log_sink:, timeout:, max_turns:, agent: nil, job: nil, mcp_servers: nil, provider_account: nil)
    Dir.mktmpdir("syrus-#{scope}") do |workspace_path|
      prior_agent = Thread.current[:syrus_current_agent]
      prior_job = Thread.current[:syrus_current_job]
      klass = self.for(provider)
      Thread.current[:syrus_current_agent] = agent if agent
      Thread.current[:syrus_current_job] = job if job
      result = Syrus::PluginInvocation.call(extension_point: :agent_provider, provider: klass, operation: :invoke_one_shot, on_decline: nil) do
        options = {
          workspace_path: workspace_path,
          user: user,
          runner: runner,
          scope: scope,
          prompt: prompt,
          log_sink: log_sink,
          timeout: timeout,
          max_turns: max_turns
        }
        options[:mcp_servers] = mcp_servers if mcp_servers
        options[:provider_account] = provider_account if provider_account
        klass.invoke_one_shot(**options)
      end
      return Syrus::PluginInvocation.value(result) unless result.is_a?(Syrus::PluginInvocation::Failed)

      raise ConfigurationError, result.message
    ensure
      Thread.current[:syrus_current_agent] = prior_agent
      Thread.current[:syrus_current_job] = prior_job
    end
  end
end
