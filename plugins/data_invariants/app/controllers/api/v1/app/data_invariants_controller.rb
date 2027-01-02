module Api
  module V1
    module App
      class DataInvariantsController < Syrus::Host::AppController
        DI = ::DataInvariants
        wrap_parameters false

        before_action :require_access
        around_action :guard_intent, if: -> { params.key?(:intent) }
        rescue_from ActiveRecord::RecordNotFound, with: :unavailable
        rescue_from ActiveRecord::ReadOnlyRecord, ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique, ActionController::ParameterMissing do
          render_error("invalid_record", I18n.t("api.data_invariants.read_unavailable"), status: :unprocessable_content)
        end

        def index
          render json: { rules: views.allowed?("rules"), checks: views.allowed?("checks"),
            violations: views.allowed?("violations"), targets: access.targets?, create_target: user.admin?,
            local_target: user.admin? && DI::Database::LocalMysql.available?(access.context) }
        end

        def targets
          deny! unless access.targets?
          payload = { targets: access.targets.order(:name).select(:id, :name, :adapter) }
          payload.merge!(connection_options) if user.admin?
          render json: payload
        end

        def target
          record = access.targets.find(id(:target_id))
          render json: { current: actions.identity(:target, record), target: target_payload(record), rules: views.rules.where(target: record).select(:id, :name) }
        end

        def create_target
          deny! unless user.admin?
          record = DI::Target.new(name: params.require(:name), adapter: params.require(:adapter))
          unless DI::Target::EXTERNAL_ADAPTERS.include?(record.adapter)
            deny! unless record.adapter == "syrus" && DI::Database::LocalMysql.available?(access.context)
          end
          save_target(record)
        end

        def update_target
          record = @selected || access.targets.find(id(:target_id))
          access.actions.authorize_target!(record, :connections)
          save_target(record)
        end

        def rules
          deny! unless views.allowed?("rules")
          render json: read.list_data_invariant_rules
        end

        def rule
          result = read(rule_id: rule_record.id).read_data_invariant_rule
          current = rule_record.current_version
          result[:current] = actions.identity(:rule, rule_record)
          result[:version] = history.version(current) if params[:intent] == "publish"
          choices = [ rule_record.active_version, current ].compact.uniq.sort_by(&:number)
          reason = result[:rule][:invalid_reason]
          can_check = user.admin? || rule_record.view_grants.exists?(user_id: user.id, resource: "checks")
          result[:rule].merge!(actions: access.permissions(rule_record.target), checks: can_check,
            violations: user.admin? || rule_record.view_grants.exists?(user_id: user.id, resource: "violations"),
            recovery: reason && I18n.t("api.data_invariants.recovery.#{reason}"),
            versions: choices.map do |version|
              { id: version.id, number: version.number, incremental: !!version.evaluation.dig("cursor", "strategy") }
            end)
          if access.actions.allowed?(:manage_job_policy, target: rule_record.target)
            repositories = writable_repositories.active.order(:owner, :name).map { |repo| { id: repo.id, slug: repo.slug } }
            current_repo = rule_record.job_settings&.dig("repository_id")
            if !current_repo || writable_repositories.exists?(id: current_repo)
              result[:rule][:policy_editor] = { repositories: repositories, settings: rule_record.job_settings || {} }
            end
          end
          links = DI::ReadQueries.new(views, rule_id: rule_record.id, before_id: id(:jobs_before)).list_data_invariant_job_links
          result.merge!(jobs: links[:job_links], jobs_before: links[:next_before_id],
            filing: DI::JobFiling.new(rule_record, access.context).preview)
          if can_check
            latest = views.checks.where(rule_id: rule_record.id, rule_version_id: rule_record.active_version_id,
              state: "completed").where.not(trigger_kind: "reconciliation").last
            result[:cursor_check] = history.check(latest) if latest
          end
          render json: result
        end

        def version
          version = history.version(rule_record.versions.find(id(:version_id)))
          target = rule_record.target
          if version[:editable] && DI::Target::EXTERNAL_ADAPTERS.include?(target.adapter) && access.actions.allowed?(:connections, target:)
            version[:target] = target_payload(target)
          end
          render json: { version: version }
        end

        def checks
          deny! unless views.allowed?("checks")
          render json: read(rule_id: id(:rule_id)).list_data_invariant_checks
        end

        def check
          record = views.checks.find(id(:check_id))
          render json: { check: history.check(record), current: actions.identity(:check, record) }
        end

        def cancel_check
          deny! unless user.admin? && params[:intent] == "cancel_check"
          render json: { state: @selected.cancel!.state }
        end

        def violations
          deny! unless views.allowed?("violations")
          scope = views.violations
          if params[:rule_id]
            scope = scope.where(rule_id: views.rules.find(id(:rule_id)).id)
          end
          if params[:check_id]
            check = views.checks.find(id(:check_id))
            scope = scope.where(rule_id: check.rule_id, id: check.occurrences.select(:violation_id))
          end
          filter = DI::ViolationFilter.new(params[:q], user)
          render json: episodes.list(filter.apply(scope), before: id(:before_id)).merge(filter: filter.tree)
        end

        def violation
          result = episodes.detail(episode, before: id(:before_id), related_before: id(:related_before), jobs_before: id(:jobs_before))
          render json: result.merge(current: actions.identity(:violation, episode))
        end

        def disposition
          access.actions.authorize_target!(episode.rule.target, :acknowledge)
          reason = params.require(:reason)
          deny! unless String === reason && DI::Violation::DECISIONS.include?(params[:decision])
          episode.tolerate!(params[:decision], reason.strip)
          render json: { id: episode.id }
        end

        def recheck
          rule = episode.rule
          version = episodes.recheck_version(episode)
          deny! unless version && version == id(:version_id)
          result = command("run", target_id: rule.target_id, rule_id: rule.id, version_id: version)
          result.delete(:check_id) unless views.checks.exists?(id: result[:check_id])
          render json: result
        end

        def preview
          invoke("test", target_id: id(:target_id), draft: draft)
        end

        def create_rule
          result = command("create", target_id: id(:target_id), name: params.require(:name), draft: draft)
          if result[:rule_id] && !user.admin?
            DI::ViewGrant.create!(rule_id: result[:rule_id], resource: "rules", user_id: user.id)
          end
          render json: result
        end

        def publish
          invoke("update", **rule_args, expected_number: id(:expected_number), draft: draft,
            confirm_same_identity: params[:confirm_same_identity] == true)
        end

        def test
          invoke("test", **rule_args, **(params.key?(:draft) ? { draft: draft } : { version_id: id(:version_id) }))
        end

        def activate
          invoke("enable", **rule_args, version_id: id(:version_id), operation: params[:operation],
            from_check_id: id(:from_check_id))
        end

        def disable
          invoke("disable", **rule_args, version_id: id(:version_id))
        end

        def run
          invoke("run", **rule_args, version_id: id(:version_id))
        end

        def file_job
          deny! unless params[:confirm] == true && id(:violation_id)
          render json: DI::JobFiling.new(rule_record, access.context).manual(violation_id: id(:violation_id),
            confirm: true, confirmation: params[:confirmation])
        end

        def job_policy
          rule_record.with_lock do
            access.actions.authorize_target!(rule_record.target, :manage_job_policy)
            previous = rule_record.job_settings&.dig("repository_id")
            writable_repositories.find(previous) if previous
            settings = params[:settings]
            deny! unless ActionController::Parameters === settings
            rule_record.assign_attributes(job_mode: params.require(:mode), job_settings: settings.to_unsafe_h.to_h,
              job_policy_user_id: user.id, pending_filing_check_id: nil)
            raise ActiveRecord::RecordInvalid.new(rule_record) unless rule_record.valid?
            repository_id = rule_record.job_settings["repository_id"]
            if repository_id
              writable_repositories.active.find(repository_id)
              deny! if DI::Filing.destination_conflict?(rule_record, repository_id)
            end
            rule_record.save!
          end
          render json: { job_policy: rule_record.job_mode }
        end

        def schedule
          access.actions.authorize_schedule!(rule_record.target)
          rule_record.update!(interval_seconds: id(:interval_seconds))
          render json: { interval_seconds: rule_record.interval_seconds }
        end

        private

        def actions = @actions ||= DI::InvariantActions.new(access)

        # Bind the owner form and its eventual POST to the same account and
        # resource. Remote tests and publication retain their own optimistic
        # checks so no database lock spans a remote query.
        def guard_intent
          key = params[:intent]
          deny! unless id(:actor) == user.id && DI.enabled?
          if key == "create_target"
            deny! unless user.admin? && %w[targets create_target].include?(action_name)
            return yield
          end

          kind = DI::InvariantActions::COMMANDS[key]&.first
          deny! unless kind
          preview = { "create_rule" => "preview", "publish" => "test", "activate" => "test" }
          allowed = request.get? ? [ kind.to_s ] : [ key, preview[key] ]
          deny! unless allowed.include?(action_name)
          deny! if key == "activate" && action_name == "test" && params.key?(:draft)
          selected_id = id(:"#{kind}_id")
          if request.post? && %w[disable run recheck cancel_check schedule disposition job_policy file_job].include?(key)
            DI::Rule.transaction do
              @selected = actions.resolve!(key, selected_id, params[:revision], lock: true)
              deny! if key == "file_job" && @selected.rule_id != id(:rule_id)
              if %w[disable run recheck].include?(key)
                version = key == "recheck" ? @selected.rule.active_version_id : @selected.active_version_id
                deny! if params.key?(:version_id) && id(:version_id) != version
                params[:version_id] = version
              end
              yield
            end
          else
            @selected = actions.resolve!(key, selected_id, params[:revision])
            yield
          end
        end

        def writable_repositories = Syrus::Host::Repositories.writable_by(user)
        def user = Syrus::Host::Current.user
        def access = @access ||= DI::AppAccess.new(user)
        def views = access.views
        def history = DI::AppHistory.new(access)
        def read(**args) = DI::ReadQueries.new(views, args.merge(before_id: id(:before_id)).compact)
        def episodes = @episodes ||= DI::ViolationHistory.new(access)
        def episode = @episode ||= views.violations.find(id(:violation_id))
        def rule_record = @rule_record ||= views.rules.find(id(:rule_id))
        def rule_args = { target_id: rule_record.target_id, rule_id: rule_record.id }
        def deny! = raise(ActiveRecord::RecordNotFound)

        def require_access
          response.headers["Cache-Control"] = "no-store"
          deny! if request.authorization.present? || !access.available?
        end

        def unavailable
          render_error("not_found", I18n.t("api.data_invariants.read_unavailable"), status: :not_found)
        end

        def id(key)
          value = params[key]
          return if value.nil?
          deny! unless /\A[1-9]\d{0,18}\z/.match?(value.to_s) && value.to_i < 2**63

          value.to_i
        end

        def draft
          value = params.require(:draft)
          deny! unless ActionController::Parameters === value

          options = value.to_unsafe_h.to_h
          cursor = options["cursor"]
          if Hash === cursor
            %w[overlap reconcile_interval_seconds].each { |key| decode_integer(cursor, key) }
          end
          binds = options["parameters"]
          if Array === binds
            binds.each do |bind|
              decode_integer(bind, "value") if Hash === bind && bind["type"] == "integer"
            end
          end
          options
        end

        def decode_integer(fields, key)
          value = fields[key]
          return unless String === value && /\A-?(?:0|[1-9]\d{0,19})\z/.match?(value)

          fields[key] = Integer(value, 10)
        end

        def invoke(name, **args)
          render json: command(name, **args)
        end

        def command(name, **args)
          args[:confirm] = true unless name == "test"
          DI::RuleTools.new(access.context, args.compact).call("#{name}_data_invariant_rule")
        end

        def target_payload(record)
          actions = access.permissions(record)
          payload = record.attributes.slice("id", "name", "adapter", "max_concurrent_checks", "max_pending_checks")
            .merge(actions: actions, in_use: actions.include?("connections") && (record.replica_credential_id.present? || record.rules.exists?))
          return payload unless actions.include?("connections") && DI::Target::EXTERNAL_ADAPTERS.include?(record.adapter)

          payload.merge(connection_options(record))
        end

        def connection_options(record = nil)
          selection = DI::ConnectionSelection.new(access.context)
          options = record ? selection.options(record) : { connections: selection.choices }
          if user.admin? && Syrus::Host::PluginRecords.find_by_name("mysql_db_browser")&.effective_enabled?
            options[:management_path] = "/db_browser"
          end
          options
        end

        def verify_target_revision!(record)
          return unless params[:intent] == "update_target"

          deny! unless actions.identity(:target, record)[:revision] == params[:revision]
          access.actions.authorize_target!(record, :connections)
        end

        def save_target(record)
          deny! if params.key?(:adapter) && params[:adapter] != record.adapter
          allowed = %w[name adapter connection_id replica_connection_id confirm_reset]
          query = request.query_parameters
          query = query.except("intent", "actor", "revision") if params[:intent]
          deny! if query.any? || (request.request_parameters.keys - allowed).any?
          deny! unless String === params.require(:name)
          deny! if params.key?(:connection_id) && ![ String, Integer ].any? { |type| type === params[:connection_id] }
          if params[:connection_id].present?
            DI::ConnectionSelection.new(access.context).bind!(record, name: params[:name], connection_id: id(:connection_id),
              replica_connection_id: id(:replica_connection_id), confirm_reset: params[:confirm_reset]) { verify_target_revision!(record) }
          else
            deny! if params.key?(:replica_connection_id) || (record.new_record? && record.adapter != "syrus")
            if record.persisted?
              record.with_lock do
                verify_target_revision!(record)
                record.update!(name: params[:name])
              end
            else
              record.update!(name: params[:name])
            end
          end
          render json: { target: target_payload(record) }
        end
      end
    end
  end
end
