require "mcp"

module Mcp::Tools
  class ProposeJobTool < MCP::Tool
    extend ProposalToolSupport

    REQUIRED_PLACEMENT_MESSAGE = <<~MSG.squish.freeze
      planned_execution.capabilities is required: declare where the work runs, for
      example {"os":["linux"]} for backend/web/frontend work or {"os":["macos"]}
      for work that genuinely needs a Mac. It is never inferred from the title or
      description.
    MSG

    tool_name "propose_job"

    description <<~DESC
      Create a Job proposal card. If epic_id is provided, confirming the
      card creates the Job under that Epic. Without epic_id, confirming
      creates an epicless direct Job.
      Syrus Epics execute as one stacked branch, not parallel branches, so a
      Job proposed into an Epic that already has Jobs is REQUIRED to set
      depends_on_job_ids to that Epic's current tail Job (read the Epic's
      Jobs first if you don't already know its current tail) — otherwise it
      would materialize as a disconnected parallel branch (no
      depends_on_job_ids naming an existing Job), a fork (chaining onto a
      Job that already has a downstream child in the Epic), or a merge
      (chaining onto more than one existing Job at once), and the tool
      rejects it before creating the proposal card. For proposing an Epic
      together with a batch of new child Jobs in one call, prefer
      propose_epic_with_jobs instead, which also validates the whole batch
      as a single chain.
      To put a Job in the MIDDLE of an Epic's chain instead of at its tail, set
      insert_after_job_id (with epic_id) to the existing Epic Job it must run
      after. Confirming the card makes the new Job depend on that anchor and
      re-points the anchor's current downstream Job (if any) at the new Job,
      in one transaction, keeping the chain a single line; the downstream
      edge keeps its satisfaction mode and stage requirement. Do not combine
      it with depends_on_job_ids, depends_on, or dependency_requirements. It
      is rejected when the anchor is not in the Epic or when the Job that
      would be pushed back has already started (is running or past queued).
      Omit it to append at the tail as described above. Inserting after the
      tail is the same as appending.
      Use dependency_requirements to set each gate by job_id or
      proposal_slug, even before confirmation. Choose success (default),
      landed, closed (any outcome), or deployment_stage with
      required_deployment_stage_name from the upstream repository. Open
      Jobs on one Epic merge train must use success because they land together.
      Omit the stage for other modes. Operators can edit each gate on
      the proposal card before confirmation. To revise via tools,
      call delete_proposal with its slug, then call this tool again with a
      new title or different input so a new slug is generated.
      A proposal's future Job ID is assigned only when the operator confirms,
      and appears as `JOB-<id>` in the next turn's system prompt under
      "Recent proposal activity".
      To attach the current whiteboard, call save_canvas first and pass the
      returned snapshot_id as "snapshot:ID" in the media array.
      To hand the implementation agent a preview panel mockup's source files,
      pass the panel's current version id as "preview_panel_version:ID" in
      the media array (show_preview's response includes version_id). Frame
      the mockup in the Job description as reference material describing the
      intended look and behavior for the implementing agent to adapt to the
      target repo's own conventions -- not boilerplate to copy verbatim.
      description is stored and rendered as Markdown after JSON decoding of
      this tool call, so write it as plain Markdown prose: real newline characters
      between paragraphs, lists, and code fences, and normal quote characters
      around quoted text. Do not write literal backslash-n sequences (`\\n`)
      into the description; those are plain text and will render as one long
      unreadable line. Do not write JSON-style escaped quotes (`\\"`, `\\'`)
      around quoted text either; write plain `"` and `'` characters.
      Set for_active_goal=true only when this proposed Job is directly in
      service of the currently active goal. Leave it false for opportunistic
      or unrelated follow-up work so that Job state changes do not wake the
      goal loop.
      Set investigation=true for a read-only "go look into X and tell me
      what you find" request (a QA walkthrough, an audit, answering a
      question about behavior) where no pull request is expected. Confirming
      such a proposal creates a Job that runs a narrative investigate ->
      report chain instead of the normal implement -> PR chain, so a
      thorough answer with no code changes is a fully successful outcome. Use
      this standalone investigation path instead of placing spike, audit-only,
      discovery-only, or investigation-style child Jobs inside an Epic; Epic
      child Jobs should be reviewable, landable implementation work.
      Leave it false (the default) for any proposal that should produce a
      code change and a PR.
      Set provider to pin the implementing provider for the filed Job (e.g.
      "muse"). Omit it (or pass "default") to keep the current behavior:
      the Job inherits the repository/user default provider at confirmation
      time. Unknown provider values are rejected before the proposal card is
      created.
      Priority is an operator-only scheduling decision. Pass priority only
      when the operator explicitly specified urgent, high, medium, or low for
      this work. Severity, production impact, recency, incident status, or
      your own recommendation do not authorize a priority. Without an explicit
      operator choice, omit priority and accept the system default (medium).
      Set planned_execution to declare where the work has to run. Nothing
      reads the proposal text to guess this, so if the work needs a host other
      than Linux you must say so here. The only supported dimension is os:
      {"os":["linux"]} for Linux work or {"os":["macos"]} for work that
      genuinely needs a macOS host. Dependencies and toolchains are installed
      during repository preparation and must not be declared as capabilities.
      Mentioning a platform in the description does nothing --
      including saying a platform is out of scope.
      planned_execution.capabilities is REQUIRED. A proposal that omits it, or
      passes empty capabilities, is rejected before the card is created --
      choose the placement yourself rather than leaving it to be guessed. Do
      not request macos speculatively: a Job planned for a host no worker
      advertises cannot start at all.
    DESC

    input_schema(
      properties: {
        epic_id: { type: "integer", description: "Optional target Epic id." },
        repo: { type: "string", description: "Repository id, name, or owner/name slug." },
        title: { type: "string", description: "Job title." },
        description: { type: "string", description: "Markdown Job description, stored and rendered as Markdown after JSON decoding. Use real newline characters for paragraphs, lists, and code fences, and plain `\"`/`'` quote characters for quoted text; do not include literal backslash-n sequences (`\\n`) or JSON-style escaped quotes (`\\\"`, `\\'`)." },
        insert_after_job_id: { type: "integer", description: "Optional. Existing Job id in the target Epic (epic_id is required) to splice this Job in after, instead of appending at the Epic's tail. The anchor's current downstream Job is re-pointed at this Job when the card is confirmed. Mutually exclusive with depends_on_job_ids, depends_on, and dependency_requirements." },
        depends_on_epic_ids: { type: "array", items: { type: "integer" }, description: "Optional existing Epic IDs this Job depends on." },
        depends_on_job_ids: { type: "array", items: { type: "integer" }, description: "Existing Job IDs this Job depends on. Required to include one of the target Epic's existing Jobs when epic_id targets a non-empty Epic — this is how a new Job chains onto that Epic's stack instead of becoming a disconnected parallel branch." },
        dependency_requirements: {
          type: "array",
          items: {
            type: "object",
            properties: {
              job_id: { type: "integer", description: "Existing Job ID this proposal depends on." },
              proposal_slug: { type: "string", description: "Job proposal slug from this chat session. Unconfirmed proposals are supported. Use the upstream repository’s configured stage." },
              satisfaction_mode: { type: "string", enum: JobDependency::SATISFACTION_MODES, description: "Defaults to success. Use closed for any terminal close, landed to wait for durable repository landing, or deployment_stage with required_deployment_stage_name for rollout-gated dependencies." },
              required_deployment_stage_name: { type: "string", description: "Configured deployment stage name required when satisfaction_mode is deployment_stage." }
            }
          },
          description: "Optional per-dependency requirements. Bare depends_on_job_ids and depends_on slugs still default to success."
        },
        depends_on: { type: "array", items: { type: "string" }, description: "Optional Job proposal slugs from this chat session. Prefer declaring a dependency when this job builds on or needs to be tested against another proposal in the same session; omit only when the work is genuinely independent. The operator can instruct otherwise." },
        media: {
          type: "array",
          items: { type: "string" },
          description: "Media references to attach to the Job. Call save_canvas first to get a snapshot ID (\"snapshot:42\"), pass chat image IDs as \"chat_image:123\", or pass a preview panel's current version id as \"preview_panel_version:42\" to hand the implementing agent that mockup's source files. Omit if no media is relevant."
        },
        route_to_backlog: { type: "boolean", description: "When true, confirming this direct Job proposal creates the Job in backlog and does not start its initial workflow. Defaults to false for the current start-normal behavior." },
        investigation: { type: "boolean", description: "When true, confirming this proposal creates a standalone read-only investigation Job (no PR expected) instead of a normal implementation Job. Use this for exploratory spike, audit-only, discovery-only, or investigation-style work rather than placing that work inside an Epic. Defaults to false." },
        bug_fix: { type: "boolean", description: "Mark this as a bug fix. Autonomous coworker approval then requires a regression spec that fails on the base revision and passes on the branch." },
        provider: { type: "string", description: "Optional implementing-provider override (e.g. \"muse\"). Omit or pass \"default\" to inherit the repository/user default provider at confirmation time." },
        priority: { type: "string", enum: Job::PRIORITIES, description: "Operator-only scheduling decision. Pass only when the operator explicitly specified urgent, high, medium, or low; severity, impact, recency, incident status, or your own recommendation do not authorize it. Otherwise omit this field and accept the system default (medium)." },
        question_eagerness: { type: "string", enum: QuestionEagerness::Base::LEVELS, description: "Optional operator-agreed question eagerness override. Leave unset unless discussed with the operator; question_eagerness_reason is required when set." },
        question_eagerness_reason: { type: "string", description: "Required with question_eagerness; records the operator's agreement." },
        planned_execution: {
          type: "object",
          properties: {
            project_label: { type: "string", description: "Optional operator-facing project or placement label, such as iOS App." },
            target_label: { type: "string", description: "Optional target graph label, such as //ios:app." },
            capabilities: {
              type: "object",
              properties: { os: { description: "One canonical OS value (linux or macos), as a string or single-item array." } },
              description: "Execution capabilities. The only permitted dimension is os; any other key is rejected."
            },
            source: { type: "string", description: "Decision provenance. Defaults to operator for this explicit override." }
          },
          description: "Optional explicit primary implementation placement. Use {\"os\":[\"macos\"]} for macOS-hosted work or {\"os\":[\"linux\"]} for Linux-hosted work. No other capability key is permitted."
        },
        for_active_goal: { type: "boolean", description: "Set true only when this proposal directly advances the currently active Chat Goal. Defaults to false so unrelated proposals are not silently attributed to the active goal." }
      },
      required: %w[repo title description]
    )

    class << self
      def call(repo:, title:, description:, server_context:, epic_id: nil, depends_on: [], depends_on_epic_ids: [], depends_on_job_ids: [], dependency_requirements: [], media: [], route_to_backlog: false, investigation: false, bug_fix: false, provider: nil, priority: "medium", question_eagerness: nil, question_eagerness_reason: nil, planned_execution: nil, for_active_goal: false, insert_after_job_id: nil)
        # Unattended coworker runs carry only a run; proposals land in the coworker's main chat.
        context = McpToolContext.from_server_context(server_context)
        response_chat = context.chat_session
        chat_session = context.owner_chat
        repository = repository_for(chat_session, repo)
        title = title.to_s.strip
        description = normalize_proposal_markdown(description).strip
        depends_on_epic_ids = normalize_integer_list(depends_on_epic_ids)
        dependency_requirements = ProposalJobDependencyRequirements.normalize(
          dependency_requirements,
          depends_on_job_ids: depends_on_job_ids,
          depends_on_slugs: depends_on
        )
        depends_on_job_ids = dependency_requirements.filter_map { |requirement| requirement["job_id"] }
        depends_on = normalize_string_list(depends_on) | dependency_requirements.filter_map { |requirement| requirement["proposal_slug"] }

        return Mcp::Tools.invalid("repo is required") if repo.to_s.strip.empty?
        return Mcp::Tools.invalid("repository not found") unless repository
        unless RepositoryPolicy.new(chat_session.user, repository).write?
          return Mcp::Tools.invalid(
            "Only a repository member with write access, or an admin, can propose a Job for #{repository.slug}."
          )
        end
        return Mcp::Tools.invalid("title is required") if title.empty?
        return Mcp::Tools.invalid("description is required") if description.empty?
        question_eagerness = question_eagerness.to_s.presence
        question_eagerness_reason = question_eagerness_reason.to_s.strip.presence
        if question_eagerness && !QuestionEagerness::Base::LEVELS.include?(question_eagerness)
          return Mcp::Tools.invalid("question_eagerness must be one of: #{QuestionEagerness::Base::LEVELS.join(', ')}")
        end
        return Mcp::Tools.invalid("question_eagerness_reason is required with question_eagerness") if question_eagerness && !question_eagerness_reason
        priority = priority.to_s
        return Mcp::Tools.invalid("priority must be one of: #{Job::PRIORITIES.join(', ')}") unless Job::PRIORITIES.include?(priority)
        provider_setting, provider_error = normalize_provider_setting(provider)
        return Mcp::Tools.invalid(provider_error) if provider_error
        planned_execution_attrs = planned_execution_attributes(planned_execution)
        return Mcp::Tools.invalid(planned_execution_attrs) if planned_execution_attrs.is_a?(String)
        goal_attrs = goal_provenance_attributes(chat_session, for_active_goal)
        return Mcp::Tools.invalid("for_active_goal requires an active Chat Goal") if goal_attrs == false

        target_epic = target_epic_for(chat_session, repository, epic_id)
        return Mcp::Tools.invalid("epic_id was not found in #{repository.slug}") if epic_id.present? && !target_epic
        if target_epic && target_epic.state.in?(%w[done archived])
          return Mcp::Tools.invalid("Epic #{epic_id} is #{target_epic.state} — cannot propose a Job into a closed Epic. Re-open the Epic or choose a different one.")
        end

        dependencies, unknown_slugs = dependency_proposals(chat_session, depends_on)
        return Mcp::Tools.invalid("unknown depends_on slug(s): #{unknown_slugs.join(', ')}") if unknown_slugs.any?
        non_job_dependency = dependencies.find { |dependency| !dependency.syrus_issue? && !dependency.job? }
        return Mcp::Tools.invalid("depends_on slug must reference a Job proposal: #{non_job_dependency.slug}") if non_job_dependency
        unknown_epic_ids = unknown_epic_dependency_ids(chat_session, depends_on_epic_ids)
        return Mcp::Tools.invalid("unknown depends_on_epic_ids: #{unknown_epic_ids.join(', ')}") if unknown_epic_ids.any?
        dependency_error = dependency_target_error(accessible_epics_for(chat_session), depends_on_epic_ids)
        return Mcp::Tools.invalid(dependency_error) if dependency_error
        unknown_job_ids = unknown_job_dependency_ids(chat_session, depends_on_job_ids)
        return Mcp::Tools.invalid("unknown depends_on_job_ids: #{unknown_job_ids.join(', ')}") if unknown_job_ids.any?
        ProposalJobDependencyRequirements.validate!(
          user: chat_session.user, chat_session: chat_session, requirements: dependency_requirements,
          target_epic_id: target_epic&.id
        )
        insert_after_job_id = Integer(insert_after_job_id, exception: false) if insert_after_job_id.present?
        if insert_after_job_id
          splice_error = insert_after_error(target_epic, insert_after_job_id, title, depends_on_job_ids, depends_on, dependency_requirements)
          return Mcp::Tools.invalid(splice_error) if splice_error
        end
        if target_epic && target_epic.jobs.exists? && !insert_after_job_id
          if (depends_on_job_ids & target_epic.jobs.pluck(:id)).empty?
            return Mcp::Tools.invalid(
              "Epic #{epic_id} already has Jobs — Syrus Epics execute as one stacked branch, not parallel " \
              "branches, so this Job must chain onto the Epic via depends_on_job_ids naming one of its " \
              "existing Jobs (read the Epic's Jobs first if you don't already know its current tail), or it " \
              "would become a disconnected parallel branch."
            )
          end

          linear_chain_error = linear_chain_violation_message(target_epic, depends_on_job_ids, title)
          return Mcp::Tools.invalid(linear_chain_error) if linear_chain_error
        end

        proposal = nil
        ChatProposal.transaction do
          proposal = chat_session.proposals.create!(
            repository: repository,
            target_epic: target_epic,
            slug: unique_slug(chat_session, title, prefix: "job"),
            title: title,
            body: description,
            kind: "job",
            depends_on_epic_ids: depends_on_epic_ids,
            depends_on_job_ids: depends_on_job_ids,
            insert_after_job_id: insert_after_job_id,
            dependency_requirements: dependency_requirements,
            media_ids: Array(media),
            route_to_backlog: ActiveModel::Type::Boolean.new.cast(route_to_backlog),
            investigation: ActiveModel::Type::Boolean.new.cast(investigation),
            provider_setting: provider_setting,
            priority: priority,
            question_eagerness: question_eagerness,
            question_eagerness_reason: question_eagerness_reason,
            proposer: proposal_proposer(server_context),
            response_chat_session: (response_chat unless response_chat == chat_session),
            **planned_execution_attrs,
            **goal_attrs
          )
          dependencies.each do |dependency|
            ChatProposalDependency.create!(proposal: proposal, depends_on: dependency)
          end
          create_proposal_message!(chat_session, proposal, text: "Job proposal proposed.")
        end

        Mcp::Tools.broadcast_proposal_created(chat_session, proposal)
        autonomy = server_context[:coworker_job_autonomy]
        if autonomy
          job = ApplicationRecord.transaction do
            result = ChatProposalFiler.new(user: chat_session.user, repository: repository).file!([ proposal ])
            result.jobs.sole.tap do |filed_job|
              filed_job.update!(filed_by_coworker_id: autonomy.fetch("coworker_id"), bug_fix: ActiveModel::Type::Boolean.new.cast(bug_fix))
            end
          end
          actor = context.agent_actor
          actor.record_job_autonomy!(authorization: autonomy, job:) if actor&.respond_to?(:record_job_autonomy!)
          Mcp::Tools.success(Mcp::Tools.proposal_payload(proposal.reload).merge(job_id: job.id, job_slug: job.slug))
        else
          Mcp::Tools.success(Mcp::Tools.proposal_payload(proposal))
        end
      rescue ActiveRecord::RecordInvalid => e
        Mcp::Tools.invalid(e.record.errors.full_messages.to_sentence)
      rescue ArgumentError => e
        Mcp::Tools.invalid(e.message)
      end

      private

      def insert_after_error(target_epic, insert_after_job_id, title, depends_on_job_ids, depends_on, dependency_requirements)
        return "insert_after_job_id requires epic_id" unless target_epic
        if depends_on_job_ids.any? || depends_on.any? || dependency_requirements.any?
          return "insert_after_job_id cannot be combined with depends_on_job_ids, depends_on, or dependency_requirements: " \
                 "the inserted Job's position is set by the anchor"
        end

        plan = EpicChainSplice.plan!(epic: target_epic, anchor_job_id: insert_after_job_id)
        EpicChainSplice.validate_final_chain!(plan, [ [ "new_job", title ] ])
        nil
      rescue ArgumentError => e
        e.message
      end

      # The caller declares where the work runs. There is no fallback: this
      # used to build a probe Job and let PlannedExecutionPlanner guess from
      # the title and description, which planned ordinary work for a macOS
      # host no worker advertises, so the Job could never start. Returning a
      # String signals an invalid request to #call.
      def planned_execution_attributes(planned_execution)
        return REQUIRED_PLACEMENT_MESSAGE unless explicit_planned_execution_capabilities?(planned_execution)

        explicit = PlannedExecutionParams.from_params({ "planned_execution" => planned_execution }.compact)
        return explicit if explicit.present?

        REQUIRED_PLACEMENT_MESSAGE
      end

      def goal_provenance_attributes(chat_session, for_active_goal)
        unless ActiveModel::Type::Boolean.new.cast(for_active_goal)
          return {
            chat_goal: nil,
            goal_prompt_snapshot: nil
          }
        end

        goal = Mcp::Tools.fresh_active_goal(chat_session)
        return false unless goal&.active?

        {
          chat_goal: goal,
          goal_prompt_snapshot: ChatProposal.goal_prompt_snapshot_for(goal)
        }
      end

      # Folds the not-yet-persisted proposal in as a synthetic node alongside
      # the target Epic's existing Jobs (and their same-epic JobDependency
      # edges), then runs it through the same single-chain graph check
      # ChatEpicProposalMaterializer uses at confirmation time. This catches
      # fork (chaining onto a Job that already has a downstream child) and
      # merge (chaining onto more than one existing Job) before the proposal
      # card is created, not just the "no chain at all" case checked above.
      def linear_chain_violation_message(target_epic, depends_on_job_ids, title)
        existing_jobs = target_epic.jobs.to_a
        new_key = "new_job"
        labels_by_key = { new_key => title }
        existing_jobs.each { |job| labels_by_key[EpicDependencyPolicy::Linear.job_key(job.id)] = job.slug }

        edges = depends_on_job_ids
                  .select { |job_id| existing_jobs.any? { |existing| existing.id == job_id } }
                  .map { |job_id| [ new_key, EpicDependencyPolicy::Linear.job_key(job_id) ] }
        JobDependency.where(job_id: existing_jobs.map(&:id), depends_on_job_id: existing_jobs.map(&:id))
                     .pluck(:job_id, :depends_on_job_id)
                     .each { |dependent_id, dependency_id| edges << [ EpicDependencyPolicy::Linear.job_key(dependent_id), EpicDependencyPolicy::Linear.job_key(dependency_id) ] }

        EpicDependencyPolicy::Linear.validate_chain!(labels_by_key: labels_by_key, edges: edges)
        nil
      rescue ArgumentError => e
        e.message
      end
    end
  end
end
