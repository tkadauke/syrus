module Incidents
  # Store identities only. Every projection, including the reverse lookup,
  # starts again from the viewer's current authority.
  class WorkTargets
    PROVIDERS = "incidents:work_target"
    RESOLVERS = {
      "job" => :job, "epic" => :epic, "run" => :run, "workflow" => :workflow, "deploy" => :deploy,
      "failure" => :plugin, "doc" => :plugin, "incident" => :incident, "repository" => :repository,
      "url" => :url, "log" => :url, "path" => :path, "component" => :component, "pr" => :pr, "commit" => :commit
    }.freeze
    FREEFORM = %w[url log path component pr commit].freeze

    def initialize(user, scope, delegated: false)
      @user = user
      @scope = scope
      @repositories = scope.repositories
      @delegated = delegated || !Syrus::Host::Current.delegated_repository_ids.nil?
    end

    def relations
      available = providers.filter_map do |provider|
        type = Syrus::Host::PluginInvocation.call(extension_point: PROVIDERS, provider: provider, operation: :target_type) do
          provider.target_type
        end
        type if type.is_a?(String)
      end
      WorkLink::RELATIONS.reject { |type, _| RESOLVERS[type] == :plugin && !available.include?(type) }
    end

    def resolve(type, ref)
      return unless ref.is_a?(String) && ref.present? && ref.bytesize <= 2048 && !ref.match?(/[[:cntrl:]]/)
      return unless FREEFORM.include?(type) || numeric?(ref)

      method = RESOLVERS[type]
      send(method, ref, type)&.then { |result| SharedText.fields(result) } if method
    rescue ActiveRecord::RecordNotFound, URI::InvalidURIError
      nil
    end

    private

    def numeric?(ref) = /\A[1-9]\d{0,17}\z/.match?(ref)

    def jobs
      Syrus::Host::JobRecord.visible_to(@user).where(repository_id: @repositories.select(:id))
    end

    def job(ref, *)
      row = jobs.find(ref)
      { title: row.title, path: "/jobs/#{row.id}", repository_id: row.repository_id, state: row.state, closure_reason: row.closure_reason }
    end

    def deploy(ref, *)
      job(ref) if jobs.exists?(id: ref, kind: "deploy")
    end

    def epic(ref, *)
      row = Syrus::Host::Epic.accessible_to(@user).where(repository_id: @repositories.select(:id)).find(ref)
      { title: row.title, path: "/epics/#{row.id}", repository_id: row.repository_id, state: row.state }
    end

    def run(ref, *)
      execution(Syrus::Host::RunRecord, ref, "RUN")
    end

    def workflow(ref, *)
      execution(Syrus::Host::WorkflowRecord, ref, "WF", "#workflow-#{ref}")
    end

    def execution(model, ref, prefix, anchor = "")
      row = model.where(job_id: jobs.select(:id)).find(ref)
      { title: "#{prefix}-#{row.id}", path: "/jobs/#{row.job_id}?tab=workflows#{anchor}", state: row.state }
    end

    def incident(ref, *)
      row = @scope.find!(ref)
      { title: row.title, path: row.web_path + "?work=1", level: row.level }
    end

    def providers = @providers ||= Syrus::Host::PluginRegistry.providers_for(PROVIDERS)

    def plugin(ref, type)
      providers.each do |provider|
        result = Syrus::Host::PluginInvocation.call(extension_point: PROVIDERS, provider: provider, operation: :resolve) do
          provider.resolve(type: type, id: ref, user: @user, repositories: @repositories, delegated: @delegated)
        end
        return result if result.is_a?(Hash)
      end
      nil
    end

    def url(ref, *)
      uri = URI.parse(ref)
      { title: ref, path: ref } if uri.is_a?(URI::HTTP) && uri.host.present? && !uri.userinfo && !ref.include?("\\") && SharedText.redact(ref) == ref
    end

    def repository(ref, *)
      { title: @repositories.find(ref).slug, path: "/repositories/#{ref}" }
    end

    def code(ref)
      id, value = ref.split(":", 2)
      return unless numeric?(id) && value.present? && SharedText.redact(value) == value

      repo = @repositories.find(id)
      suffix = yield(value)
      { title: "#{repo.slug} · #{value}", path: "https://github.com/#{repo.slug}/#{suffix}" } if suffix
    end

    def pr(ref, *)
      code(ref) { |value| "pull/#{value}" if numeric?(value) }
    end

    def commit(ref, *)
      code(ref) { |value| "commit/#{value}" if /\A[0-9a-f]{7,64}\z/i.match?(value) }
    end

    def path(ref, *)
      code(ref) do |value|
        parts = value.split("/", -1)
        next if parts.intersect?([ "", ".", ".." ])

        "blob/HEAD/" + parts.map { |part| ERB::Util.url_encode(part) }.join("/")
      end
    end

    def component(ref, *)
      code(ref) { "" }
    end
  end
end
