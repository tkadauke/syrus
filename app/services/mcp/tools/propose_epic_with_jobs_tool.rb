require "mcp"

module Mcp::Tools
  class ProposeEpicWithJobsTool < MCP::Tool
    # Shares only normalize_provider_setting with the support module: every
    # other helper here is a user-scoped or epic-scoped variant defined below,
    # and methods defined directly on this class shadow the module's
    # same-named helpers, so this adds no behavior change beyond the provider
    # normalization.
    extend ProposalToolSupport

    tool_name "propose_epic_with_jobs"

    description <<~DESC
      Propose one Epic and its child Syrus Jobs as a single confirmation card.
      If epic.epic_id is provided, the card proposes child Jobs under that
      existing Epic instead of creating a new Epic.
      Job depends_on entries reference sibling job slugs in the same call or
      Job proposal slugs from other proposal cards in this chat session.
      Confirming the card creates the Epic, child Jobs, and sibling Job
      dependencies in one Syrus transaction.
      Child Jobs must be implementation-shaped: each child should produce a
      reviewable, landable code, product, configuration, or directly
      supporting documentation change intended to become a PR. Do not include
      spike, audit-only, discovery-only, or investigation-style child Jobs in
      an Epic. Put read-only exploratory work in a standalone propose_job card
      with investigation=true instead. Documentation-only child Jobs are not
      useful unless the documentation directly supports the product/code/config
      change being landed; usually include that documentation in the relevant
      implementation child Job.
      Child Jobs must form a SINGLE LINEAR DEPENDENCY CHAIN — Syrus Epics
      execute as one stacked branch, not parallel branches, so no two child
      Jobs may share a common dependency (fan-out) or a common dependent
      (fan-in). For a fresh Epic, omit jobs[].depends_on for a straight
      top-to-bottom chain: when a non-first child omits depends_on,
      depends_on_job_ids, depends_on_epic_ids and dependency_requirements,
      Syrus defaults it to depend
      on the immediately preceding child slug in the jobs array before
      validation. Explicit dependency values are respected as written. This is
      validated and rejected before the proposal card is created — fix the
      dependency edges and call the tool again rather than expecting the
      operator to catch a branching graph at confirmation time.
      If epic.epic_id targets an existing Epic that already has child Jobs,
      the chain requirement extends to those existing Jobs too: at least one
      new child must set jobs[].depends_on_job_ids to the existing Epic's
      current tail Job (read the Epic's Jobs first if you don't already know
      it), or the new batch will float as a disconnected parallel branch and
      be rejected the same as any other fan-out.
      To splice the new children into the MIDDLE of an existing Epic's chain
      instead of appending them at its tail, set epic.insert_after_job_id
      (with epic.epic_id) to the existing Epic Job they must run after. The
      children stay a linear chain among themselves (omitted depends_on
      defaults to the previous child), the first child depends on the anchor,
      and confirming re-points the anchor's current downstream Job at the
      last child in one transaction, keeping its satisfaction mode and stage
      requirement. The first child must not set depends_on_job_ids,
      dependency_requirements, or cross-card depends_on, and no child may
      name an existing Epic Job in depends_on_job_ids. It is rejected when
      the anchor is not in the Epic or when the Job that would be pushed back
      has already started (running, or past queued). Omit it to append at the
      tail.
      Use epic.dependency_requirements for Job gates that apply to every child.
      Use epic.depends_on and epic.depends_on_proposal_slugs only for Epics.
      Use jobs[].dependency_requirements to set each gate by job_id or
      proposal_slug, even before confirmation. Choose success (default),
      landed, closed (any outcome), or deployment_stage with
      required_deployment_stage_name from the upstream repository. Open
      Jobs on one Epic merge train must use success because they land together.
      Omit the stage for other modes. Operators can edit each gate on
      the proposal card before confirmation. To revise via tools,
      call delete_proposal with its slug, then call this tool again with a
      new slug. Reusing a withdrawn slug is an error.
      A proposal's future Epic and Job IDs are assigned only when the operator
      confirms, and appear as `EPIC-<id>` and `JOB-<id>` in the next turn's
      system prompt under "Recent proposal activity".
      To sequence multiple epics, set epic.depends_on_proposal_slugs on each
      dependent epic card — the system resolves slugs to Epic IDs at
      confirmation time, making post-confirmation add_epic_dependency calls
      unnecessary.
      To sequence this epic after another, set epic.depends_on — this blocks
      ALL child jobs from starting until the referenced epics complete. To block
      only a specific child job while siblings proceed in parallel, use
      jobs[].depends_on_epic_ids instead. When an operator says "set the
      dependency" or "remember to wire the dependency," prefer epic.depends_on
      unless you have a specific reason why some sibling jobs should start sooner.
      Set for_active_goal=true only when this proposed Epic bundle is directly
      in service of the currently active goal. Leave it false for opportunistic
      or unrelated follow-up work so that child Job state changes do not wake
      the goal loop.
      Set jobs[].provider to pin the implementing provider for that child Job
      (e.g. "muse"). Omit it (or pass "default") to keep the current
      behavior: the Job inherits the repository/user default provider at
      confirmation time. Each child is pinned independently; unknown provider
      values are rejected before the proposal card is created.
      Priority is an operator-only scheduling decision. Pass jobs[].priority
      only when the operator explicitly specified urgent, high, medium, or low
      for that work. Severity, production impact, recency, incident status, or
      your own recommendation do not authorize a priority, and you must not
      infer relative priorities among children. Without an explicit operator
      choice, omit jobs[].priority on every child and accept the system
      default (medium).
      Set jobs[].planned_execution to declare where each child has to run.
      Nothing reads the child Job text to guess this, so if a child needs a
      host other than Linux you must say so here. The only supported dimension
      is os: {"os":["linux"]} or {"os":["macos"]}. Dependencies and
      toolchains are installed during repository preparation. Mentioning
      a platform in a description does nothing -- including saying a platform is out of scope.
      jobs[].planned_execution.capabilities is REQUIRED on every child. A batch
      where any child omits it, or passes empty capabilities, is rejected
      before the cards are created -- choose each child's placement yourself
      rather than leaving it to be guessed. Do not request macos
      speculatively: a Job planned for a host no worker advertises cannot
      start at all.
      epic.description and jobs[].description are stored and rendered as
      Markdown after JSON decoding of this tool call, so write them as plain
      Markdown prose: real newline characters between paragraphs, lists, and
      code fences, and normal quote characters around quoted text. Do not
      write literal backslash-n sequences (`\\n`) or JSON-style escaped
      quotes (`\\"`, `\\'`) into either field.
    DESC

    JOB_REQUIREMENTS = {
      type: "array",
      items: {
        type: "object",
        properties: {
          job_id: { type: "integer" },
          proposal_slug: { type: "string" },
          satisfaction_mode: { type: "string", enum: JobDependency::SATISFACTION_MODES },
          required_deployment_stage_name: { type: "string" }
        }
      }
    }.freeze

    input_schema(
      properties: {
        epic: {
          type: "object",
          properties: {
            slug: { type: "string", description: "Stable Epic proposal slug unique within this chat session. The form epic:<number> is reserved for filed Epics." },
            epic_id: { type: "integer", description: "Optional existing Epic id to receive the proposed child Jobs." },
            insert_after_job_id: { type: "integer", description: "Optional, requires epic_id. Existing Job id in that Epic to splice the child chain in after, instead of appending at the tail. The anchor's current downstream Job is re-pointed at the last child on confirmation. The first child must not declare its own upstream dependencies." },
            title: { type: "string", description: "Epic title." },
            description: { type: "string", description: "Markdown Epic description, stored and rendered as Markdown after JSON decoding. Use real newline characters for paragraphs, lists, and code fences, and plain `\"`/`'` quote characters for quoted text; do not include literal backslash-n sequences (`\\n`) or JSON-style escaped quotes (`\\\"`, `\\'`)." },
            target_repo: { type: "string", description: "Repository slug owner/name. Defaults to the chat repository." },
            dependency_requirements: JOB_REQUIREMENTS.merge(
              description: "Whole-Epic Job gates. Name one job_id or external Job proposal_slug per entry. Default success. For deployment_stage, specify required_deployment_stage_name from the upstream repository."
            ),
            depends_on_job_ids: { type: "array", items: { type: "integer" }, description: "Existing Job IDs this Epic depends on." },
            depends_on_proposal_slugs: { type: "array", items: { type: "string" }, description: "Epic proposal slugs in this chat session that this Epic depends on. Declaring this here wires the epic-to-epic dependency automatically at confirmation time — preferred over calling add_epic_dependency afterward." },
            depends_on: { type: "array", items: { type: "string" }, description: "Proposal slugs or string-encoded Epic ids (e.g. `epic:42`) this Epic depends on. Blocks ALL child jobs from starting until these epics complete. Use this when the whole epic must wait for upstream work; use `jobs[].depends_on_epic_ids` only when individual jobs need to wait while siblings can proceed independently." }
          },
          required: %w[slug]
        },
        jobs: {
          type: "array",
          items: {
            type: "object",
            properties: {
              slug: { type: "string", description: "Stable sibling job slug unique within this chat session." },
              target_repo: { type: "string", description: "Repository slug owner/name." },
              title: { type: "string", description: "Child Job title." },
              description: { type: "string", description: "Markdown child Job prompt/body for a reviewable, landable implementation Job. Do not use Epic children for spike, audit-only, discovery-only, or investigation-style work; propose a standalone investigation=true Job for read-only exploration. Documentation belongs here only when it directly supports the product/code/config change being landed, usually in the same child Job as that change. Stored and rendered as Markdown after JSON decoding. Use real newline characters for paragraphs, lists, and code fences, and plain `\"`/`'` quote characters for quoted text; do not include literal backslash-n sequences (`\\n`) or JSON-style escaped quotes (`\\\"`, `\\'`)." },
              depends_on_epic_ids: { type: "array", items: { type: "integer" }, description: "Existing Epic IDs this child Job (not the whole epic) depends on. Use when only this specific job must wait for an upstream epic while sibling jobs in the same epic can start sooner. For whole-epic sequencing, prefer `epic.depends_on`." },
              depends_on_job_ids: { type: "array", items: { type: "integer" }, description: "Existing Job IDs this child Job depends on. This is the ONLY way to chain a new child Job onto an existing Epic's already-materialized Jobs when epic.epic_id targets a non-empty Epic — depends_on (below) only reaches slugs proposed in this same session, not real Job IDs. Required on at least one new child whenever the target Epic already has Jobs, naming that Epic's current tail Job, or the proposal is rejected as a disconnected parallel branch." },
              dependency_requirements: JOB_REQUIREMENTS.merge(
                description: "Optional per-dependency requirements for this child. Bare depends_on_job_ids and depends_on slugs default to success. Use job_id or proposal_slug (including unfiled cards) with success, landed, closed or deployment_stage plus required_deployment_stage_name from the upstream repository. Open siblings land together and require success."
              ),
              depends_on: { type: "array", items: { type: "string" }, description: "Sibling job slugs or job proposal slugs from other cards in this chat session. Child Jobs must form a single linear chain: no two children may share a dependency or a dependent, and a fan-in, fan-out, or otherwise unordered graph is rejected before the card is created. For a fresh Epic with a straight top-to-bottom chain, omit depends_on on each non-first job and Syrus defaults it to the immediately preceding job slug in the jobs array when no other dependencies or requirements are supplied. Explicit values are never overwritten. When epic.epic_id targets a non-empty existing Epic, use depends_on_job_ids to name the existing tail Job instead of relying on array-order inference across the persisted-Epic boundary." },
              provider: { type: "string", description: "Optional implementing-provider override for this child Job (e.g. \"muse\"). Omit or pass \"default\" to inherit the repository/user default provider at confirmation time." },
              priority: { type: "string", enum: Job::PRIORITIES, description: "Operator-only scheduling decision. Pass only when the operator explicitly specified urgent, high, medium, or low for this child; never infer it from severity, impact, recency, incident status, your own recommendation, or relative ordering among children. Otherwise omit this field and accept the system default (medium)." },
              question_eagerness: { type: "string", enum: QuestionEagerness::Base::LEVELS, description: "Optional operator-agreed question eagerness override. Leave unset unless discussed with the operator; question_eagerness_reason is required when set." },
              question_eagerness_reason: { type: "string", description: "Required with question_eagerness; records the operator's agreement." },
              planned_execution: {
                type: "object",
                properties: {
                  project_label: { type: "string" },
                  target_label: { type: "string" },
                  capabilities: {
                    type: "object",
                    properties: { os: { description: "One canonical OS value (linux or macos), as a string or single-item array." } },
                    description: "The only permitted capability dimension is os; any other key is rejected."
                  },
                  source: { type: "string" }
                },
                description: "Optional explicit primary implementation placement. Use {\"os\":[\"macos\"]} or {\"os\":[\"linux\"]}; no other capability key is permitted."
              },
              media: {
                type: "array",
                items: { type: "string" },
                description: "Media references to attach to this child Job. Call save_canvas first to get a snapshot ID (\"snapshot:42\"), or pass chat image IDs as \"chat_image:123\". Omit if no media is relevant."
              }
            },
            required: %w[slug title description]
          },
          description: "Child Jobs to create if the Epic proposal is confirmed."
        },
        for_active_goal: { type: "boolean", description: "Set true only when this Epic bundle directly advances the currently active Chat Goal. Defaults to false so unrelated proposals are not silently attributed to the active goal." }
      },
      required: %w[epic jobs]
    )

    class << self
      def call(epic:, jobs:, server_context:, for_active_goal: false)
        # Unattended coworker runs carry only a run; proposals land in the coworker's main chat.
        context = McpToolContext.from_server_context(server_context)
        response_chat = context.chat_session
        chat_session = context.owner_chat
        user = chat_session.user

        epic_attrs = normalize_hash(epic)
        job_attrs = Array(jobs).map { |job| normalize_hash(job) }
        return Mcp::Tools.invalid("jobs must include at least one child Job") if job_attrs.empty?

        normalized_epic = normalize_epic(epic_attrs)
        target_epic = target_epic_for(user, normalized_epic[:epic_id])
        return Mcp::Tools.invalid("unknown epic_id: #{normalized_epic[:epic_id]}") if normalized_epic[:epic_id] && !target_epic
        if target_epic&.state&.in?(%w[done archived])
          return Mcp::Tools.invalid("Epic #{normalized_epic[:epic_id]} is #{target_epic.state} — cannot propose a Job into a closed Epic. Re-open the Epic or choose a different one.")
        end

        normalized_epic[:title] = target_epic.title if target_epic && normalized_epic[:title].blank?
        normalized_epic[:description] = target_epic.description.to_s if target_epic && normalized_epic[:description].blank?

        epic_repository = target_epic&.repository || repository_for(user, chat_session, normalized_epic[:target_repo])
        return Mcp::Tools.invalid("unknown epic target_repo: #{normalized_epic[:target_repo]}") unless epic_repository
        unless RepositoryPolicy.new(user, epic_repository).write?
          return Mcp::Tools.invalid(
            "Only a repository member with write access, or an admin, can propose an Epic for #{epic_repository.slug}."
          )
        end
        if target_epic && normalized_epic[:target_repo].present? && normalized_epic[:target_repo] != epic_repository.slug
          return Mcp::Tools.invalid("epic target_repo must match existing Epic repository")
        end

        normalized_jobs = job_attrs.map { |job| normalize_job(job, default_repo: epic_repository.slug) }
        normalized_jobs.each do |job|
          job[:dependency_requirements] = ProposalJobDependencyRequirements.normalize(
            job[:raw_dependency_requirements],
            depends_on_job_ids: job[:depends_on_job_ids],
            depends_on_slugs: job[:depends_on]
          )
          job[:depends_on_job_ids] = job[:dependency_requirements].filter_map { |requirement| requirement["job_id"] }
          job[:depends_on] = normalize_string_list(job[:depends_on]) | job[:dependency_requirements].filter_map { |requirement| requirement["proposal_slug"] }
        end
        explicit_branching_error = explicit_sibling_branching_message(normalized_jobs)
        return Mcp::Tools.invalid(explicit_branching_error) if explicit_branching_error

        default_linear_sibling_dependencies(normalized_jobs, target_epic, inserting: normalized_epic[:insert_after_given])
        validation_error = validate_payload(chat_session, user, normalized_epic, normalized_jobs, target_epic)
        return Mcp::Tools.invalid(validation_error) if validation_error
        dependency_error = validate_epic_dependencies(chat_session, user, normalized_epic[:depends_on])
        return Mcp::Tools.invalid(dependency_error) if dependency_error
        goal_attrs = goal_provenance_attributes(chat_session, for_active_goal)
        return Mcp::Tools.invalid("for_active_goal requires an active Chat Goal") if goal_attrs == false

        job_repositories = {}
        normalized_jobs.each do |job|
          repository = repository_for(user, chat_session, job[:target_repo])
          return Mcp::Tools.invalid("unknown job target_repo for #{job[:slug]}: #{job[:target_repo]}") unless repository
          return Mcp::Tools.invalid("proposal item #{job[:slug]} target_repo must match the Epic target_repo") unless repository.id == epic_repository.id

          job[:planned_execution_attrs] = planned_execution_attributes(repository, job)
          return Mcp::Tools.invalid("proposal item #{job[:slug]} #{job[:planned_execution_attrs]}") if job[:planned_execution_attrs].is_a?(String)

          job_repositories[job[:slug]] = repository
        end

        proposal = nil
        ApplicationRecord.transaction do
          proposer = proposal_proposer(server_context)
          proposal = upsert_epic_proposal(chat_session, epic_repository, normalized_epic, target_epic, goal_attrs, proposer, response_chat)
          replace_epic_dependency_edges(proposal, chat_session, normalized_epic)
          child_by_slug = upsert_child_proposals(chat_session, proposal, job_repositories, normalized_jobs, goal_attrs, proposer, response_chat)
          replace_dependency_edges(chat_session, child_by_slug, normalized_jobs)
          chat_session.messages.create!(
            role: "assistant",
            proposal: proposal,
            content: { "text" => "Epic proposal proposed." }
          )
        end

        Mcp::Tools.broadcast_proposal_created(chat_session, proposal)
        Mcp::Tools.success(payload_for(proposal.reload))
      rescue ActiveRecord::RecordInvalid => e
        Mcp::Tools.invalid(e.record.errors.full_messages.to_sentence)
      rescue ArgumentError => e
        Mcp::Tools.invalid(e.message)
      end

      private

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

      def normalize_hash(value)
        value.to_h.transform_keys(&:to_s)
      end

      def normalize_epic(epic)
        requirements = ProposalJobDependencyRequirements.normalize(
          epic["dependency_requirements"], depends_on_job_ids: normalize_integer_list(epic["depends_on_job_ids"])
        )
        {
          slug: epic["slug"].to_s.strip,
          epic_id: Integer(epic["epic_id"], exception: false),
          insert_after_job_id: Integer(epic["insert_after_job_id"], exception: false),
          insert_after_given: epic["insert_after_job_id"].present?,
          title: epic["title"].to_s.strip,
          description: normalize_proposal_markdown(epic["description"]).strip,
          target_repo: epic["target_repo"].to_s.strip,
          depends_on_job_ids: requirements.filter_map { |entry| entry["job_id"] },
          dependency_requirements: requirements,
          depends_on: normalize_string_list(epic["depends_on"]) | normalize_string_list(epic["depends_on_proposal_slugs"])
        }
      end

      def normalize_job(job, default_repo:)
        provider_setting, provider_error = normalize_provider_setting(job["provider"])
        {
          slug: job["slug"].to_s.strip,
          title: job["title"].to_s.strip,
          description: normalize_proposal_markdown(job["description"]).strip,
          target_repo: job["target_repo"].to_s.strip.presence || default_repo,
          depends_on_epic_ids: normalize_integer_list(job["depends_on_epic_ids"]),
          depends_on_job_ids: normalize_integer_list(job["depends_on_job_ids"]),
          depends_on: normalize_string_list(job["depends_on"]),
          raw_dependency_requirements: job["dependency_requirements"],
          dependency_requirements: [],
          provider_setting: provider_setting,
          provider_error: provider_error,
          priority: job.fetch("priority", "medium").to_s,
          question_eagerness: job["question_eagerness"].to_s.presence,
          question_eagerness_reason: job["question_eagerness_reason"].to_s.strip.presence,
          planned_execution: job["planned_execution"],
          media_ids: Array(job["media"])
        }
      end

      # Each child declares where it runs. There is no fallback: this used to
      # build a probe Job and let PlannedExecutionPlanner guess from the
      # child's title and description, which planned ordinary work for a macOS
      # host no worker advertises, so the Job could never start. Returning a
      # String signals an invalid request, matching this tool's convention.
      def planned_execution_attributes(_repository, job)
        unless explicit_planned_execution_capabilities?(job[:planned_execution])
          return Mcp::Tools::ProposeJobTool::REQUIRED_PLACEMENT_MESSAGE
        end

        explicit = PlannedExecutionParams.from_params({ "planned_execution" => job[:planned_execution] }.compact)
        return explicit if explicit.present?

        Mcp::Tools::ProposeJobTool::REQUIRED_PLACEMENT_MESSAGE
      end

      def normalize_string_list(value)
        Array(value).map { |item| item.to_s.strip }.reject(&:empty?).uniq
      end

      def normalize_integer_list(value)
        Array(value).filter_map { |item| Integer(item, exception: false) }.uniq
      end

      def explicit_sibling_branching_message(jobs)
        slugs = jobs.map { |job| job[:slug] }
        return if slugs.any?(&:empty?) || slugs.uniq.length != slugs.length

        sibling_dependencies_by_slug = jobs.to_h { |job| [ job[:slug], job[:depends_on] & slugs ] }

        sibling_dependencies_by_slug.each_value do |dependency_slugs|
          next unless dependency_slugs.length > 1

          return linear_chain_message_for(dependency_slugs, slugs)
        end

        dependents_by_dependency = Hash.new { |hash, key| hash[key] = [] }
        sibling_dependencies_by_slug.each do |slug, dependency_slugs|
          dependency_slugs.each { |dependency_slug| dependents_by_dependency[dependency_slug] << slug }
        end

        dependents_by_dependency.each_value do |dependent_slugs|
          next unless dependent_slugs.length > 1

          return linear_chain_message_for(dependent_slugs, slugs)
        end

        nil
      end

      def linear_chain_message_for(offending_slugs, slugs)
        ordered_offenders = slugs & offending_slugs
        "Epic child dependency graph must be a single chain; child slugs are unordered or branching: #{ordered_offenders.join(', ')}. Add sibling depends_on edges to make one chain."
      end

      def default_linear_sibling_dependencies(jobs, target_epic, inserting: false)
        return if target_epic&.jobs&.exists? && !inserting

        jobs.each_with_index do |job, index|
          next if index.zero?
          next if job[:depends_on].any? || job[:depends_on_job_ids].any? || job[:depends_on_epic_ids].any?

          job[:depends_on] = [ jobs.fetch(index - 1).fetch(:slug) ]
          job[:dependency_requirements] = ProposalJobDependencyRequirements.normalize([], depends_on_slugs: job[:depends_on])
        end
      end

      def validate_payload(chat_session, user, epic, jobs, target_epic)
        return "epic slug is required" if epic[:slug].empty?
        return "epic title is required" if epic[:title].empty?
        return "epic description is required" if epic[:description].empty?
        return "epic cannot depend on itself" if epic[:depends_on].include?(epic[:slug])

        slugs = jobs.map { |job| job[:slug] }
        return "child job slugs must be unique" if slugs.uniq.length != slugs.length
        return "epic slug must not duplicate a child job slug" if slugs.include?(epic[:slug])

        all_incoming_slugs = [ epic[:slug] ] + slugs
        job_slugs = epic[:dependency_requirements].filter_map { |entry| entry["proposal_slug"] }
        return "epic cannot depend on itself or its children" if job_slugs.intersect?(all_incoming_slugs)

        confirmed = chat_session.proposals.confirmed.where(slug: all_incoming_slugs).pick(:slug)
        return "proposal #{confirmed} is already confirmed" if confirmed

        withdrawn_collision = chat_session.proposals.withdrawn.where(slug: all_incoming_slugs).pluck(:slug).first
        if withdrawn_collision
          return "slug '#{withdrawn_collision}' was already used and withdrawn in this session; use a different slug for the revised proposal"
        end

        jobs.each do |job|
          return "job slug is required" if job[:slug].empty?
          return "proposal item #{job[:slug]} title is required" if job[:title].empty?
          return "proposal item #{job[:slug]} description is required" if job[:description].empty?
          return "proposal item #{job[:slug]} target_repo is required" if job[:target_repo].empty?
          return "proposal item #{job[:slug]} cannot depend on itself" if job[:depends_on].include?(job[:slug])
          return "proposal item #{job[:slug]} #{job[:provider_error]}" if job[:provider_error]
          return "proposal item #{job[:slug]} priority must be one of: #{Job::PRIORITIES.join(', ')}" unless Job::PRIORITIES.include?(job[:priority])
          if job[:question_eagerness] && !QuestionEagerness::Base::LEVELS.include?(job[:question_eagerness])
            return "proposal item #{job[:slug]} question_eagerness must be one of: #{QuestionEagerness::Base::LEVELS.join(', ')}"
          end
          if job[:question_eagerness] && !job[:question_eagerness_reason]
            return "proposal item #{job[:slug]} question_eagerness_reason is required with question_eagerness"
          end
        end

        jobs.each do |job|
          ProposalJobDependencyRequirements.validate!(
            user: user, chat_session: chat_session, requirements: job[:dependency_requirements],
            sibling_slugs: slugs, target_epic_id: target_epic&.id
          )
        rescue ArgumentError => e
          return "proposal item #{job[:slug]} #{e.message}"
        end

        visible_jobs = job_scope_for(user)
        visible_epics = epic_scope_for(user)
        unknown_job_ids = epic[:depends_on_job_ids] - visible_jobs.where(id: epic[:depends_on_job_ids]).pluck(:id)
        return "unknown epic depends_on_job_ids: #{unknown_job_ids.join(', ')}" if unknown_job_ids.any?
        ProposalJobDependencyRequirements.validate!(
          user: user, chat_session: chat_session, requirements: epic[:dependency_requirements], target_epic_id: target_epic&.id
        )
        unknown_epic_ids = jobs.flat_map { |job| job[:depends_on_epic_ids] }.uniq
        unknown_epic_ids -= visible_epics.where(id: unknown_epic_ids).pluck(:id)
        return "unknown job depends_on_epic_ids: #{unknown_epic_ids.join(', ')}" if unknown_epic_ids.any?
        target_error = invalid_dependency_target_message(visible_epics.where(id: jobs.flat_map { |job| job[:depends_on_epic_ids] }.uniq))
        return target_error if target_error
        return "depends_on would create a cycle" if cyclic?(jobs)
        return insert_after_error(epic, jobs, target_epic) if epic[:insert_after_given]

        linear_chain_error = linear_chain_violation_message(jobs, target_epic)
        return linear_chain_error if linear_chain_error

        nil
      end

      # Validates epic.insert_after_job_id: the anchor must be a Job in the
      # target Epic, the first child must not declare its own upstream, and
      # the Epic's end state must still be one chain.
      def insert_after_error(epic, jobs, target_epic)
        return "epic.insert_after_job_id requires epic.epic_id" unless target_epic
        return "epic.insert_after_job_id must be an integer Job id" unless epic[:insert_after_job_id]

        slugs = jobs.map { |job| job[:slug] }
        existing_ids = target_epic.jobs.pluck(:id)
        named = jobs.flat_map { |job| job[:depends_on_job_ids] } & existing_ids
        return "epic.insert_after_job_id cannot be combined with depends_on_job_ids on existing Jobs of the Epic" if named.any?

        order = EpicChainSplice.order_segment(slugs, jobs.to_h { |job| [ job[:slug], job[:depends_on] & slugs ] })
        head = jobs.find { |job| job[:slug] == order.first }
        if head[:depends_on_job_ids].any? || (head[:depends_on] - slugs).any? || head[:dependency_requirements].any?
          return "epic.insert_after_job_id cannot be combined with explicit dependencies on the first child (#{head[:slug]}): " \
                 "its position is set by the anchor"
        end

        plan = EpicChainSplice.plan!(epic: target_epic, anchor_job_id: epic[:insert_after_job_id])
        job_by_slug = jobs.index_by { |job| job[:slug] }
        EpicChainSplice.validate_final_chain!(plan, order.map { |slug| [ slug, job_by_slug.fetch(slug)[:title] ] })
        nil
      rescue ArgumentError => e
        e.message
      end

      def linear_chain_violation_message(jobs, target_epic)
        existing_jobs = target_epic ? target_epic.jobs.to_a : []
        return nil if jobs.length <= 1 && existing_jobs.empty?

        slugs = jobs.map { |job| job[:slug] }
        labels_by_key = slugs.index_by(&:itself)
        edges = jobs.flat_map do |job|
          sibling_edges = (job[:depends_on] & slugs).map { |dependency_slug| [ job[:slug], dependency_slug ] }
          existing_edges = job[:depends_on_job_ids]
                              .select { |job_id| existing_jobs.any? { |existing| existing.id == job_id } }
                              .map { |job_id| [ job[:slug], EpicDependencyPolicy::Linear.job_key(job_id) ] }
          sibling_edges + existing_edges
        end

        if existing_jobs.any?
          existing_jobs.each { |job| labels_by_key[EpicDependencyPolicy::Linear.job_key(job.id)] = job.slug }
          JobDependency.where(job_id: existing_jobs.map(&:id), depends_on_job_id: existing_jobs.map(&:id))
                       .pluck(:job_id, :depends_on_job_id)
                       .each { |dependent_id, dependency_id| edges << [ EpicDependencyPolicy::Linear.job_key(dependent_id), EpicDependencyPolicy::Linear.job_key(dependency_id) ] }
        end

        EpicDependencyPolicy::Linear.validate_chain!(labels_by_key: labels_by_key, edges: edges)
        nil
      rescue ArgumentError => e
        e.message
      end

      def cyclic?(jobs)
        slugs = jobs.map { |job| job[:slug] }
        dependencies_by_slug = jobs.to_h { |job| [ job[:slug], job[:depends_on] & slugs ] }
        visiting = {}
        visited = {}

        visit = lambda do |slug|
          return true if visiting[slug]
          return false if visited[slug]

          visiting[slug] = true
          if dependencies_by_slug.fetch(slug).any? { |dependency| visit.call(dependency) }
            return true
          end

          visiting.delete(slug)
          visited[slug] = true
          false
        end

        dependencies_by_slug.keys.any? { |slug| visit.call(slug) }
      end

      def validate_epic_dependencies(chat_session, user, depends_on)
        depends_on.each do |token|
          if ChatProposal::EPIC_ID_TOKEN.match?(token)
            epic_id = token.split(":", 2).last
            epic = epic_scope_for(user).find_by(id: epic_id)
            return "unknown depends_on Epic id: #{epic_id}" unless epic

            target_error = invalid_dependency_target_message([ epic ])
            return target_error if target_error
          else
            proposal = chat_session.proposals.find_by(slug: token)
            return "unknown depends_on slug: #{token}" unless proposal
            return "depends_on slug must reference an Epic proposal: #{token}" unless proposal.epic?

            target_error = invalid_dependency_target_message([ proposal.epic ].compact)
            return target_error if target_error
          end
        end

        nil
      end

      def invalid_dependency_target_message(targets)
        Array(targets).each do |target|
          ProposalDependencyValidator.validate!(target)
        rescue ArgumentError => e
          return e.message
        end

        nil
      end

      def repository_for(user, chat_session, slug)
        if slug.blank?
          repository = chat_session.repository
          return repository unless repository&.archived?

          return nil
        end

        owner, name = slug.split("/", 2)
        return nil if owner.blank? || name.blank?

        # Cross-repo Epic proposals are allowed only within the current user's
        # active, membership-visible repository scope.
        Repository.accessible_to(user).active.find_by(owner: owner, name: name)
      end

      def target_epic_for(user, epic_id)
        return unless epic_id

        Epic.accessible_to(user).includes(:repository).find_by(id: epic_id)
      end

      def upsert_epic_proposal(chat_session, repository, epic, target_epic, goal_attrs, proposer, response_chat)
        proposal = chat_session.proposals.find_or_initialize_by(slug: epic[:slug])
        proposal.assign_attributes(
          repository: repository,
          target_epic: target_epic,
          parent_proposal: nil,
          title: epic[:title],
          body: epic[:description],
          kind: "epic",
          labels: nil,
          depends_on_job_ids: epic[:depends_on_job_ids],
          dependency_requirements: epic[:dependency_requirements],
          insert_after_job_id: epic[:insert_after_job_id],
          epic_depends_on_tokens: JSON.generate(epic[:depends_on]),
          state: "proposed",
          edited_at: proposal.persisted? ? Time.current : nil,
          proposer: proposer,
          response_chat_session: (response_chat unless response_chat == chat_session),
          **goal_attrs
        )
        proposal.save!
        proposal
      end

      def upsert_child_proposals(chat_session, parent, repositories_by_slug, jobs, goal_attrs, proposer, response_chat)
        child_by_slug = {}
        jobs.each_with_index do |job, index|
          child = chat_session.proposals.find_or_initialize_by(slug: job[:slug])
          if child.persisted? && child.parent_proposal_id.present? && child.parent_proposal_id != parent.id
            raise ActiveRecord::RecordInvalid.new(child.tap { |record| record.errors.add(:slug, "already belongs to another Epic proposal") })
          end

          child.assign_attributes(
            repository: repositories_by_slug.fetch(job[:slug]),
            parent_proposal: parent,
            child_position: index,
            title: job[:title],
            body: job[:description],
            kind: "syrus_issue",
            labels: nil,
            depends_on_epic_ids: job[:depends_on_epic_ids],
            depends_on_job_ids: job[:depends_on_job_ids],
            dependency_requirements: job[:dependency_requirements],
            provider_setting: job[:provider_setting],
            priority: job[:priority],
            question_eagerness: job[:question_eagerness],
            question_eagerness_reason: job[:question_eagerness_reason],
            **job.fetch(:planned_execution_attrs),
            media_ids: job[:media_ids],
            state: "proposed",
            edited_at: child.persisted? ? Time.current : nil,
            proposer: proposer,
            response_chat_session: (response_chat unless response_chat == chat_session),
            **goal_attrs
          )
          child.save!
          child_by_slug[job[:slug]] = child
        end
        child_by_slug
      end

      def replace_dependency_edges(chat_session, child_by_slug, jobs)
        child_by_slug.each_value { |proposal| proposal.dependency_edges.destroy_all }
        jobs.each do |job|
          proposal = child_by_slug.fetch(job[:slug])
          job[:depends_on].each do |dependency_slug|
            ChatProposalDependency.create!(
              proposal: proposal,
              depends_on: child_by_slug[dependency_slug] || chat_session.proposals.find_by!(slug: dependency_slug)
            )
          end
        end
      end

      def replace_epic_dependency_edges(proposal, chat_session, epic)
        epic_slugs = epic[:depends_on].reject { |token| ChatProposal::EPIC_ID_TOKEN.match?(token) }
        job_slugs = epic[:dependency_requirements].filter_map { |entry| entry["proposal_slug"] }
        proposal.dependency_edges.destroy_all
        slugs = epic_slugs | job_slugs
        cards = chat_session.proposals.where(slug: slugs).index_by(&:slug)
        slugs.each do |slug|
          target = cards.fetch(slug) { raise ArgumentError, "unknown depends_on slug: #{slug}" }
          ChatProposalDependency.create!(proposal: proposal, depends_on: target)
        end
      end

      def payload_for(proposal)
        media_previews = media_previews_for(proposal)
        {
          slug: proposal.slug,
          title: proposal.title,
          description: proposal.body,
          state: proposal.state,
          kind: proposal.kind,
          target_epic: Mcp::Tools.target_epic_payload(proposal),
          depends_on: proposal.epic_dependency_tokens,
          depends_on_proposal_slugs: proposal.epic_dependency_slugs,
          depends_on_job_ids: proposal.depends_on_job_ids || [],
          dependency_requirements: ProposalJobDependencyRequirements.for_proposal(proposal),
          insertion: proposal.insertion_json,
          goal_provenance: App::GoalProvenancePayload.for(proposal),
          proposer: App::ChatMessagePayload.proposer_json(proposal),
          child_jobs: proposal.child_proposals.map do |child|
            {
              slug: child.slug,
              title: child.title,
              description: child.body,
              state: child.state,
              target_repo: child.repository&.slug,
              depends_on_epic_ids: child.depends_on_epic_ids,
              depends_on_job_ids: child.depends_on_job_ids,
              dependency_requirements: child.dependency_requirements || [],
              provider_setting: child.provider_setting,
              provider: child.provider_setting,
              planned_execution: child.planned_execution_json,
              media: child.media_ids || [],
              media_previews: Array(child.media_ids).filter_map { |ref| media_previews[ref] },
              priority: child.priority,
              goal_provenance: App::GoalProvenancePayload.for(child),
              proposer: App::ChatMessagePayload.proposer_json(child),
              depends_on: child.dependencies.order(:slug).pluck(:slug),
              materialized: Mcp::Tools.materialized_payload(child)
            }
          end
        }
      end

      def media_previews_for(proposal)
        refs = proposal.child_proposals.flat_map { |child| Array(child.media_ids) }.uniq
        refs.group_by { |ref| ChatMediaRef.split(ref).first }.each_with_object({}) do |(kind, kind_refs), previews|
          source = ChatMediaSources.for_kind(kind)
          next unless source

          wanted = kind_refs.to_set
          Array(source.list_chat_media(chat_session: proposal.chat_session)).each do |entry|
            ref = entry[:id].to_s
            previews[ref] = entry if wanted.include?(ref)
          end
        end
      end

      def job_scope_for(user)
        user.admin? ? Job.visible_to(user, scope: Job.all) : Job.visible_to(user)
      end

      def epic_scope_for(user)
        user.admin? ? Epic.all : Epic.accessible_to(user)
      end
    end
  end
end
