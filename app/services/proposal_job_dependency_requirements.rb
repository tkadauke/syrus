class ProposalJobDependencyRequirements
  TARGET_KEYS = %w[job_id depends_on_job_id].freeze
  PROPOSAL_KEYS = %w[proposal_slug depends_on slug].freeze

  def self.normalize(raw_requirements, depends_on_job_ids: [], depends_on_slugs: [])
    new(raw_requirements, depends_on_job_ids: depends_on_job_ids, depends_on_slugs: depends_on_slugs).normalize
  end

  def self.for_proposal(proposal)
    normalize(proposal.dependency_requirements, depends_on_job_ids: proposal.depends_on_job_ids)
  end

  def self.validate_train!(mode, label)
    return if mode == "success"

    raise ArgumentError, I18n.t("services.proposal_dependencies.same_train", mode: mode, target: label)
  end

  def initialize(raw_requirements, depends_on_job_ids: [], depends_on_slugs: [])
    @raw_requirements = raw_requirements
    @depends_on_job_ids = depends_on_job_ids
    @depends_on_slugs = depends_on_slugs
  end

  def normalize
    explicit = Array(raw_requirements).map { |entry| normalize_entry(entry) }
    explicit_job_ids = explicit.filter_map { |requirement| requirement["job_id"] }

    bare_job_requirements = Array(depends_on_job_ids).filter_map { |id| Integer(id, exception: false) }
      .uniq
      .reject { |id| explicit_job_ids.include?(id) }
      .map { |id| success_requirement("job_id" => id) }

    explicit_slugs = explicit.filter_map { |entry| entry["proposal_slug"] }
    bare_slugs = Array(depends_on_slugs).map { |slug| slug.to_s.strip }.reject(&:empty?).uniq - explicit_slugs
    bare_proposals = bare_slugs.map { |slug| success_requirement("proposal_slug" => slug) }

    (explicit + bare_job_requirements + bare_proposals).tap { |requirements| validate_unique_targets!(requirements) }
  end

  def self.validate!(user:, requirements:, chat_session: nil, sibling_slugs: [], target_epic_id: nil)
    external_slugs = requirements.filter_map { |entry| entry["proposal_slug"] } - sibling_slugs
    jobs = Job.visible_to(user).where(id: requirements.filter_map { |entry| entry["job_id"] }).index_by(&:id)
    proposals = chat_session ? chat_session.proposals.where(slug: external_slugs).index_by(&:slug) : {}
    seen = Set.new

    requirements.each do |entry|
      slug = entry["proposal_slug"]
      mode = entry.fetch("satisfaction_mode")
      if sibling_slugs.include?(slug)
        validate_train!(mode, slug)
        next
      end

      target = if slug
        proposal_target!(user, proposals[slug], slug)
      else
        jobs.fetch(entry.fetch("job_id")) { |id| raise ArgumentError, "unknown job depends_on_job_ids: #{id}" }
      end
      raise ArgumentError, "duplicate dependency requirement for #{target.slug}" unless seen.add?(target)

      validate_train_target!(target_epic_id, target, mode)
      ProposalDependencyValidator.validate!(
        target, satisfaction_mode: mode, required_deployment_stage_name: entry["required_deployment_stage_name"]
      )
    end
    true
  end

  def self.validate_train_target!(epic_id, target, mode)
    return unless epic_id
    return if target.is_a?(Job) && target.closed?

    upstream_id = target.is_a?(Job) ? target.epic_id : target.target_epic_id || target.parent_proposal&.target_epic_id
    validate_train!(mode, target.slug) if upstream_id == epic_id
  end

  def self.proposal_target!(user, proposal, slug)
    raise ArgumentError, "unknown depends_on slug(s): #{slug}" unless proposal
    unless proposal.direct_job_proposal?
      raise ArgumentError, "depends_on slug must reference a Job proposal: #{slug}"
    end

    if proposal.job_id
      target = Job.visible_to(user).find_by(id: proposal.job_id)
      return target if target
    elsif proposal.proposed? && Repository.accessible_to(user).active.exists?(id: proposal.effective_repository&.id)
      return proposal
    end

    raise ArgumentError, I18n.t("services.proposal_dependencies.unavailable", target: slug)
  end

  private

  attr_reader :raw_requirements, :depends_on_job_ids, :depends_on_slugs

  def normalize_entry(entry)
    return success_requirement("job_id" => Integer(entry, exception: false)) if integerish?(entry)

    source = entry.respond_to?(:to_h) ? entry.to_h.deep_stringify_keys : {}
    job_id = TARGET_KEYS.filter_map { |key| Integer(source[key], exception: false) }.first
    proposal_slug = PROPOSAL_KEYS.filter_map { |key| source[key].to_s.strip.presence }.first
    if job_id.blank? == proposal_slug.blank?
      raise ArgumentError, "each dependency requirement must include exactly one of job_id or proposal_slug"
    end

    satisfaction_mode = source["satisfaction_mode"].to_s.strip.presence || "success"
    unless JobDependency::SATISFACTION_MODES.include?(satisfaction_mode)
      raise ArgumentError, "satisfaction_mode must be one of: #{JobDependency::SATISFACTION_MODES.join(', ')}"
    end

    required_stage = source["required_deployment_stage_name"].to_s.strip.presence
    if satisfaction_mode == "deployment_stage" && required_stage.blank?
      raise ArgumentError, "required_deployment_stage_name is required for deployment-stage dependencies"
    end
    if satisfaction_mode != "deployment_stage" && required_stage.present?
      raise ArgumentError, "required_deployment_stage_name is only allowed for deployment-stage dependencies"
    end

    {
      "job_id" => job_id,
      "proposal_slug" => proposal_slug,
      "satisfaction_mode" => satisfaction_mode,
      "required_deployment_stage_name" => required_stage
    }.compact
  end

  def success_requirement(target)
    target.merge(
      "satisfaction_mode" => "success",
      "required_deployment_stage_name" => nil
    ).compact
  end

  def integerish?(value)
    Integer(value, exception: false).present?
  end

  def validate_unique_targets!(requirements)
    seen = {}
    requirements.each do |requirement|
      key = requirement["job_id"] ? [ "job", requirement["job_id"] ] : [ "proposal", requirement["proposal_slug"] ]
      raise ArgumentError, "duplicate dependency requirement for #{key.last}" if seen[key]

      seen[key] = true
    end
  end
end
