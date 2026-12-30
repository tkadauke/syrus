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
      resolve_many(type, [ ref ])[ref]
    end

    def resolve_many(type, refs)
      method = RESOLVERS[type]
      return {} unless method

      valid = refs.uniq.select do |ref|
        ref.is_a?(String) && ref.present? && ref.bytesize <= 2048 && !ref.match?(/[[:cntrl:]]/) &&
          (FREEFORM.include?(type) || numeric?(ref))
      end
      return {} if valid.empty?

      results = FREEFORM.include?(type) ? freeform(method, valid) : send(method, valid, type)
      results.transform_values { |result| SharedText.fields(result) }
    end

    private

    def numeric?(ref) = /\A[1-9]\d{0,17}\z/.match?(ref)

    def jobs
      Syrus::Host::JobRecord.visible_to(@user).where(repository_id: @repositories.select(:id))
    end

    def project(scope, refs)
      scope.where(id: refs).to_h { |row| [ row.id.to_s, yield(row) ] }
    end

    def job(refs, *, scope: jobs)
      project(scope, refs) do |row|
        { title: row.title, path: "/jobs/#{row.id}", repository_id: row.repository_id, state: row.state, closure_reason: row.closure_reason }
      end
    end

    def deploy(refs, *)
      job(refs, scope: jobs.where(kind: "deploy"))
    end

    def epic(refs, *)
      project(Syrus::Host::Epic.accessible_to(@user).where(repository_id: @repositories.select(:id)), refs) do |row|
        { title: row.title, path: "/epics/#{row.id}", repository_id: row.repository_id, state: row.state }
      end
    end

    def run(refs, *)
      execution(Syrus::Host::RunRecord, refs, "RUN")
    end

    def workflow(refs, *)
      execution(Syrus::Host::WorkflowRecord, refs, "WF") { |row| "#workflow-#{row.id}" }
    end

    def execution(model, refs, prefix)
      project(model.where(job_id: jobs.select(:id)), refs) do |row|
        anchor = yield(row) if block_given?
        { title: "#{prefix}-#{row.id}", path: "/jobs/#{row.job_id}?tab=workflows#{anchor}", state: row.state }
      end
    end

    def incident(refs, *)
      project(@scope.scope, refs) { |row| { title: row.title, path: row.web_path + "?work=1", level: row.level } }
    end

    def providers = @providers ||= Syrus::Host::PluginRegistry.providers_for(PROVIDERS)

    def plugin(refs, type)
      providers.each do |provider|
        result = Syrus::Host::PluginInvocation.call(extension_point: PROVIDERS, provider: provider, operation: :resolve_many) do
          provider.resolve_many(type: type, ids: refs, user: @user, repositories: @repositories, delegated: @delegated)
        end
        return result if result.is_a?(Hash)
      end
      {}
    end

    def freeform(method, refs)
      ids = refs.map { |ref| ref.partition(":").first }.select { |id| numeric?(id) }
      repos = @repositories.where(id: ids).index_by { |repo| repo.id.to_s }
      refs.each_with_object({}) do |ref, results|
        target = send(method, ref, repos)
        results[ref] = target if target
      rescue URI::InvalidURIError
        next
      end
    end

    def url(ref, *)
      uri = URI.parse(ref)
      { title: ref, path: ref } if uri.is_a?(URI::HTTP) && uri.host.present? && !uri.userinfo && !ref.include?("\\") && SharedText.redact(ref) == ref
    end

    def repository(refs, *)
      project(@repositories, refs) { |row| { title: row.slug, path: "/repositories/#{row.id}" } }
    end

    def code(ref, repos)
      id, value = ref.split(":", 2)
      return unless numeric?(id) && value.present? && SharedText.redact(value) == value

      repo = repos[id] || return
      suffix = yield(value)
      { title: "#{repo.slug} · #{value}", path: "https://github.com/#{repo.slug}/#{suffix}" } if suffix
    end

    def pr(ref, repos)
      code(ref, repos) { |value| "pull/#{value}" if numeric?(value) }
    end

    def commit(ref, repos)
      code(ref, repos) { |value| "commit/#{value}" if /\A[0-9a-f]{7,64}\z/i.match?(value) }
    end

    def path(ref, repos)
      code(ref, repos) do |value|
        parts = value.split("/", -1)
        next if parts.intersect?([ "", ".", ".." ])

        "blob/HEAD/" + parts.map { |part| ERB::Util.url_encode(part) }.join("/")
      end
    end

    def component(ref, repos)
      code(ref, repos) { "" }
    end
  end
end
