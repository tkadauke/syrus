module Api
  module V1
    module App
      class SearchController < Syrus::Host::AppController
        BUILT_IN_TYPES = %w[job epic chat repository].freeze
        BUILT_IN_TYPE_OPTIONS = [
          { type: "job", label: "Jobs" },
          { type: "epic", label: "Epics" },
          { type: "chat", label: "Chats" },
          { type: "repository", label: "Repositories" }
        ].freeze
        BUILT_IN_FILTER_SUBJECTS = {
          "job"        => :job,
          "epic"       => :epic,
          "chat"       => :chat_message,
          "repository" => :repository
        }.freeze
        COMMON_FILTER_FIELDS = %w[repository_id created_at updated_at].freeze
        DEFAULT_LIMIT = 30
        MAX_LIMIT = 100
        FTS_BATCH_SIZE = 100
        MAX_FTS_BATCHES = 5
        CHAT_GROUPED_MATCH_LIMIT = 3

        def index
          query = search_query
          if query.length < 2
            render_error("bad_request", "query must be at least 2 characters.", status: :bad_request)
            return
          end

          selected_types = search_types
          unless selected_types
            render_error("bad_request", "types must be one of: #{types.join(', ')}.", status: :bad_request)
            return
          end

          if controls_only_requested?
            render json: {
              results: [],
              filter: active_filter_tree,
              controls: {
                types: type_options,
                filter_schema: filter_schema(selected_types)
              }
            }
            return
          end

          limit = search_limit
          rows = selected_types.flat_map { |type| typed_rows(type, query, limit) }
          rows = grouped_chat_rows(rows)
          rows = normalized_rows(rows)
          rows.sort_by! do |row|
            [ row.fetch(:priority), row.fetch(:rank), row.fetch(:type_order), row.fetch(:ordinal) ]
          end
          rows = rows.first(limit)
          @search_result_rows = rows

          payload = {
            results: self.class.serialize_results(rows, controller: self, user: Syrus::Host::Current.user),
            filter: active_filter_tree
          }
          if ActiveModel::Type::Boolean.new.cast(params[:controls])
            payload[:controls] = {
              types: type_options,
              filter_schema: filter_schema(selected_types)
            }
          end
          render json: payload
        end

        private

        def search_query
          params[:query].to_s.strip.presence || legacy_search_query
        end

        def legacy_search_query
          raw_q = params[Syrus::Host::Filters::QueryParam::PARAM_NAME].to_s
          return "" if raw_q.blank? || active_filter_tree.present?

          raw_q.strip
        end

        def active_filter_tree
          @active_filter_tree ||= Syrus::Host::Filters::QueryParam.decode(params[Syrus::Host::Filters::QueryParam::PARAM_NAME])
        end

        # Built-in types plus whatever enabled plugins contribute through
        # :search_source. Ordering is stable -- plugin types sort after the
        # built-ins -- so type_order stays meaningful.
        def self.types
          BUILT_IN_TYPES + search_source_providers.map { |provider| provider.search_type.to_s }
        end

        def self.filter_subjects
          BUILT_IN_FILTER_SUBJECTS.merge(
            search_source_providers.to_h { |p| [ p.search_type.to_s, p.filter_subject ] }
          )
        end

        def self.type_options
          BUILT_IN_TYPE_OPTIONS + search_source_providers.map do |provider|
            type = provider.search_type.to_s
            label = provider.respond_to?(:search_type_label) ? provider.search_type_label.to_s : type.humanize.pluralize
            { type: type, label: label }
          end
        end

        def self.search_source_providers
          Syrus::Host::PluginRegistry.providers_for("global_search:source").select do |provider|
            provider.respond_to?(:search_type) &&
              provider.respond_to?(:search_rows) &&
              provider.respond_to?(:result_json)
          end
        end

        def self.source_for(type, controller: nil)
          BuiltInSearchSource.for(type, controller: controller) ||
            search_source_providers.find { |provider| provider.search_type.to_s == type.to_s }
        end

        def types = self.class.types
        def filter_subjects = self.class.filter_subjects
        def type_options = self.class.type_options
        def source_for(type) = self.class.source_for(type, controller: self)

        def search_types
          raw_types = Array.wrap(params[:types]).compact_blank
          all_types = types
          raw_types = all_types if raw_types.empty?
          raw_types = raw_types.map(&:to_s).uniq
          return unless (raw_types - all_types).empty?

          raw_types
        end

        def search_limit
          params.fetch(:limit, DEFAULT_LIMIT).to_i.clamp(1, MAX_LIMIT)
        end

        def controls_only_requested?
          params[:controls] == "only"
        end

        def typed_rows(type, query, limit)
          rows = search_rows(type, query, limit)
          return [] if rows.empty?

          rows.each_with_index.map do |row, index|
            row.merge(
              type: type,
              type_order: types.index(type),
              priority: row.fetch(:priority, 0),
              ordinal: index
            )
          end
        end

        def normalized_rows(rows)
          ranked_rows = rows.reject { |row| row.fetch(:priority).negative? }
          return rows.map { |row| row.merge(rank: 0.0) } if ranked_rows.empty?

          min_rank, max_rank = ranked_rows.map { |row| row.fetch(:rank).to_f }.minmax
          denominator = max_rank.to_f - min_rank.to_f

          rows.map do |row|
            normalized_rank =
              if row.fetch(:priority).negative? || denominator.zero?
                0.0
              else
                (row.fetch(:rank).to_f - min_rank.to_f) / denominator
              end

            row.merge(rank: normalized_rank)
          end
        end

        def search_rows(type, query, limit)
          source = source_for(type)
          return [] unless source

          if source.respond_to?(:filtered_search_rows) && active_filter_tree.present?
            tree = filter_tree_for_subject(active_filter_tree, source.filter_subject)
            return source.filtered_search_rows(query: query, user: Syrus::Host::Current.user, limit: limit, tree: tree) if tree
          end

          apply_filter_to_rows(type, Array(source.search_rows(query: query, user: Syrus::Host::Current.user, limit: limit)), source.row_id_key)
        end

        def job_search_rows(query, limit)
          rows = merge_slug_rows(
            ranked_accessible_rows(
              type: "job", query: query, limit: limit, index: GlobalSearch::JobIndex, model: Syrus::Host::JobRecord, id_key: :job_id
            ),
            job_slug_rows(query)
          )
          apply_filter_to_rows("job", rows, :job_id).first(limit)
        end

        def epic_search_rows(query, limit)
          rows = merge_slug_rows(
            ranked_accessible_rows(
              type: "epic", query: query, limit: limit, index: GlobalSearch::EpicIndex, model: Syrus::Host::Epic, id_key: :epic_id
            ),
            epic_slug_rows(query)
          )
          apply_filter_to_rows("epic", rows, :epic_id).first(limit)
        end

        def chat_search_rows(query, limit)
          rows = []
          offset = 0
          batches_scanned = 0

          loop do
            batch = Syrus::Host::ChatMessageSearchIndex.search_candidates(query, limit: FTS_BATCH_SIZE, offset: offset)
            batches_scanned += 1
            eligible_batch = reject_unsearchable_chat_rows(batch)
            rows.concat(apply_filter_to_rows("chat", eligible_batch, :chat_message_id))
            break if rows.length >= limit || batch.length < FTS_BATCH_SIZE || batches_scanned >= MAX_FTS_BATCHES

            offset += FTS_BATCH_SIZE
          end

          merge_slug_rows(rows, chat_slug_rows(query))
            .then { |merged_rows| apply_filter_to_rows("chat", merged_rows, :chat_message_id) }
            .first(limit)
        end

        def repository_search_rows(query, limit)
          normalized_query = query.to_s.strip.downcase
          repositories = Syrus::Host::RepositoryRecord.accessible_to(Syrus::Host::Current.user)
            .where("LOWER(name) = ?", normalized_query)

          owner, name = normalized_query.split("/", 2)
          if owner.present? && name.present?
            repositories = repositories.or(
              Syrus::Host::RepositoryRecord.accessible_to(Syrus::Host::Current.user).where("LOWER(owner) = ? AND LOWER(name) = ?", owner, name)
            )
          end

          repositories.order(:owner, :name).limit(limit).map do |repository|
            {
              repository_id: repository.id,
              priority: -1,
              rank: 0.0,
              snippet: "<mark>#{ERB::Util.html_escape(repository.slug)}</mark>"
            }
          end
        end

        def reject_unsearchable_chat_rows(rows)
          return rows if rows.empty?

          ids = rows.filter_map { |row| row[:chat_message_id]&.to_i }
          active_ids = searchable_chat_messages.where(id: ids).distinct.ids.to_set
          rows.select { |row| active_ids.include?(row[:chat_message_id].to_i) }
        end

        def searchable_chat_messages
          Syrus::Host::ChatMessageRecord
            .active
            .joins(chat_session: :chat_participants)
            .merge(Syrus::Host::ChatSessionRecord.active)
            .where(chat_participants: { user_id: Syrus::Host::Current.user.id, hidden_at: nil })
        end

        def apply_filter_to_rows(type, rows, id_key)
          return rows if rows.empty? || active_filter_tree.blank?

          subject = filter_subjects.fetch(type)
          tree = filter_tree_for_subject(active_filter_tree, subject)
          return rows if tree.blank?

          ids = rows.filter_map { |row| row[id_key]&.to_i }
          filtered_ids = filtered_scope(type, ids, tree).pluck(:id).to_set
          rows.select { |row| filtered_ids.include?(row[id_key].to_i) }
        end

        def accessible_rows(rows, model, id_key)
          ids = rows.filter_map { |row| row[id_key]&.to_i }
          accessible_ids = model.accessible_to(Syrus::Host::Current.user).where(id: ids).pluck(:id).to_set
          rows.select { |row| accessible_ids.include?(row[id_key].to_i) }
        end

        def ranked_accessible_rows(type:, query:, limit:, index:, model:, id_key:)
          rows = []
          offset = 0
          batches_scanned = 0

          loop do
            batch = index.search(query, limit: FTS_BATCH_SIZE, offset: offset)
            batches_scanned += 1
            eligible_batch = accessible_rows(batch, model, id_key)
            rows.concat(apply_filter_to_rows(type, eligible_batch, id_key))
            break if rows.length >= limit || batch.length < FTS_BATCH_SIZE || batches_scanned >= MAX_FTS_BATCHES

            offset += FTS_BATCH_SIZE
          end

          rows.first(limit)
        end

        def filtered_scope(type, ids, tree)
          source = source_for(type)
          raise ArgumentError, "unknown search result type: #{type.inspect}" unless source

          source.filtered_scope(ids: ids, tree: tree, user: Syrus::Host::Current.user)
        end

        def filter_tree_for_subject(tree, subject)
          pruned = prune_filter_node(tree, subject)
          return if pruned.blank?

          serialized = Syrus::Host::Filters::Ast.serialize(Syrus::Host::Filters::Ast.parse(pruned))
          return if serialized == Syrus::Host::Filters::Ast.serialize(Syrus::Host::Filters::Ast::EMPTY)

          serialized
        end

        def prune_filter_node(raw, subject)
          node = raw.to_h.transform_keys(&:to_s)

          if node["and"].is_a?(Array)
            children = node["and"].filter_map { |child| prune_filter_node(child, subject) }
            return nil if children.empty?

            { "and" => children }
          elsif node["or"].is_a?(Array)
            children = node["or"].filter_map { |child| prune_filter_node(child, subject) }
            return nil if children.empty?

            { "or" => children }
          elsif node["not"].is_a?(Hash)
            child = prune_filter_node(node["not"], subject)
            child ? { "not" => child } : nil
          elsif node["field"].present?
            Syrus::Host::Filters::Registry.exists?(node["field"], subject: subject) ? node : nil
          end
        end

        def filter_schema(selected_types)
          if selected_types.length == 1
            Syrus::Host::Filters::Schema.for(subject: filter_subjects.fetch(selected_types.first), user: Syrus::Host::Current.user)
          else
            COMMON_FILTER_FIELDS.map { |field| Syrus::Host::Filters::Schema.chip_for(field, user: Syrus::Host::Current.user, subject: :job) }
          end
        end

        def merge_slug_rows(search_rows, slug_rows)
          return search_rows if slug_rows.empty?

          slug_rows_by_id = slug_rows.index_by { |row| slug_row_id(row) }
          upgraded_search_rows = search_rows.map do |row|
            slug_row = slug_rows_by_id.delete(slug_row_id(row))
            slug_row ? row.merge(slug_row) : row
          end

          slug_rows_by_id.values + upgraded_search_rows
        end

        def slug_row_id(row)
          (row[:job_id] || row[:epic_id] || row[:chat_message_id]).to_i
        end

        def job_slug_rows(query)
          job_ids = query.scan(/\bJOB-(\d+)\b/i).flatten.map(&:to_i).uniq
          exact_slug = query.to_s.strip
          return [] if job_ids.empty? && exact_slug.blank?

          jobs = Syrus::Host::JobRecord.visible_to(Syrus::Host::Current.user)
          jobs.where(id: job_ids)
            .or(jobs.where(slug: job_ids.map { |id| "JOB-#{id}" }))
            .or(jobs.where(slug: exact_slug))
            .map do |job|
            {
              job_id: job.id,
              priority: -1,
              rank: 0.0,
              snippet: "<mark>#{ERB::Util.html_escape(job.slug)}</mark>"
            }
          end
        end

        def epic_slug_rows(query)
          epic_numbers = query.scan(/\bEPIC-(\d+)\b/i).flatten.map(&:to_i).uniq
          return [] if epic_numbers.empty?

          Syrus::Host::Epic.accessible_to(Syrus::Host::Current.user).where(number: epic_numbers).map do |epic|
            {
              epic_id: epic.id,
              priority: -1,
              rank: 0.0,
              snippet: "<mark>#{ERB::Util.html_escape(epic.slug)}</mark>"
            }
          end
        end

        def chat_slug_rows(query)
          match = query.to_s.strip.match(/\ACHAT-(\d+)\z/i)
          return [] unless match

          message = searchable_chat_messages
            .where(chat_session_id: match[1].to_i, role: %w[user assistant])
            .order(created_at: :desc, id: :desc)
            .first
          return [] unless message

          [
            {
              chat_message_id: message.id,
              chat_session_id: message.chat_session_id,
              priority: -1,
              rank: 0.0,
              snippet: "<mark>CHAT-#{message.chat_session_id}</mark>"
            }
          ]
        end

        # Sources can reauthorize a whole page at once. Preserve mixed-type
        # ranking and omit any rows that disappeared during the final read.
        def self.serialize_results(rows, controller:, user:)
          results = {}.compare_by_identity
          rows.group_by { |row| row.fetch(:type) }.each do |type, group|
            source = source_for(type, controller: controller)
            next unless source

            if source.respond_to?(:results_by_id)
              batch = source.results_by_id(rows: group, user: user)
              group.each { |row| results[row] = batch[row.fetch(source.row_id_key)] }
            else
              group.each { |row| results[row] = source.result_json(row: row, user: user) }
            end
          end
          rows.filter_map { |row| results[row] }
        end

        def job_result_json(row)
          job = jobs_by_id[row.fetch(:job_id).to_i]
          return unless job

          {
            type: "job",
            id: job.id,
            slug: job.slug,
            title: job.issue_title.to_s,
            snippet: row.fetch(:snippet),
            rank: row.fetch(:rank),
            path: job_path(job),
            state: job.state,
            repository_slug: job.repository.slug,
            created_at: job.created_at&.iso8601
          }
        end

        def epic_result_json(row)
          epic = epics_by_id[row.fetch(:epic_id).to_i]
          return unless epic

          {
            type: "epic",
            id: epic.id,
            slug: epic.slug,
            title: epic.title.to_s,
            snippet: row.fetch(:snippet),
            rank: row.fetch(:rank),
            path: epic_path(epic),
            state: epic.state,
            repository_slug: epic.repository.slug,
            created_at: epic.created_at&.iso8601
          }
        end

        def chat_result_json(row)
          message = chat_messages_by_id[row.fetch(:chat_message_id).to_i]
          return unless message

          chat_session = message.chat_session
          payload = {
            type: "chat",
            id: message.id,
            title: chat_title(chat_session),
            snippet: row.fetch(:snippet),
            rank: row.fetch(:rank),
            path: chat_path(chat_session, message_id: message.id),
            state: nil,
            repository_slug: chat_session.repository&.slug,
            badges: chat_result_badges.fetch(chat_session.id, []),
            created_at: message.created_at&.iso8601
          }
          if row.key?(:grouped_matches)
            payload[:grouped_matches] = row.fetch(:grouped_matches).filter_map { |match_row| chat_grouped_match_json(match_row) }
            payload[:total_match_count] = row.fetch(:total_match_count)
            payload[:has_more_matches] = row.fetch(:has_more_matches)
          end
          payload
        end

        def repository_result_json(row)
          repository = repositories_by_id[row.fetch(:repository_id).to_i]
          return unless repository

          {
            type: "repository",
            id: repository.id,
            title: repository.slug,
            snippet: row.fetch(:snippet),
            rank: row.fetch(:rank),
            path: repository_path(repository),
            state: repository.archived? ? "archived" : "active",
            repository_slug: nil,
            created_at: repository.created_at&.iso8601
          }
        end

        def chat_grouped_match_json(row)
          message = chat_messages_by_id[row.fetch(:chat_message_id).to_i]
          return unless message

          {
            id: message.id,
            snippet: row.fetch(:snippet),
            path: chat_path(message.chat_session, message_id: message.id),
            created_at: message.created_at&.iso8601
          }
        end

        def jobs_by_id
          @jobs_by_id ||= Syrus::Host::JobRecord.visible_to(Syrus::Host::Current.user).includes(:repository).where(id: result_ids(:job_id)).index_by(&:id)
        end

        def epics_by_id
          @epics_by_id ||= Syrus::Host::Epic.accessible_to(Syrus::Host::Current.user).includes(:repository).where(id: result_ids(:epic_id)).index_by(&:id)
        end

        def chat_messages_by_id
          @chat_messages_by_id ||= searchable_chat_messages
            .where(id: result_ids(:chat_message_id))
            .includes(chat_session: :attached_repositories)
            .distinct
            .index_by(&:id)
        end

        def repositories_by_id
          @repositories_by_id ||= Syrus::Host::RepositoryRecord.accessible_to(Syrus::Host::Current.user).where(id: result_ids(:repository_id)).index_by(&:id)
        end

        def chat_result_badges
          @chat_result_badges ||= Syrus::Host::ChatResultBadges.for(chat_messages_by_id.values.map(&:chat_session))
        end

        def result_ids(key)
          @result_ids ||= {}
          @result_ids[key] ||= begin
            ids = []
            search_result_rows.each do |row|
              value = row[key]
              ids << value.to_i if value.present?
              row.fetch(:grouped_matches, []).each do |match_row|
                match_value = match_row[key]
                ids << match_value.to_i if match_value.present?
              end
            end
            ids
          end
        end

        def search_result_rows
          @search_result_rows ||= []
        end

        def chat_title(chat_session)
          chat_session.title.presence || Syrus::Host::ChatSessionRecord.fallback_title_for(chat_session.repository)
        end

        def grouped_chat_rows(rows)
          chat_rows_by_session = {}
          grouped_session_ids = []

          rows.filter_map do |row|
            next row unless row.fetch(:type) == "chat"

            chat_session_id = row[:chat_session_id]
            next row if chat_session_id.blank?

            chat_session_id = chat_session_id.to_i
            grouped_session_ids << chat_session_id unless chat_rows_by_session.key?(chat_session_id)
            chat_rows_by_session[chat_session_id] ||= []
            chat_rows_by_session[chat_session_id] << row
            nil
          end + grouped_session_ids.map { |chat_session_id| grouped_chat_row(chat_rows_by_session.fetch(chat_session_id)) }
        end

        def grouped_chat_row(rows)
          representative, *additional_matches = rows
          representative.merge(
            grouped_matches: additional_matches.first(CHAT_GROUPED_MATCH_LIMIT),
            total_match_count: rows.length,
            has_more_matches: additional_matches.length > CHAT_GROUPED_MATCH_LIMIT
          )
        end

        class BuiltInSearchSource
          SOURCES = {}

          def self.for(type, controller:)
            return unless controller

            source_class = SOURCES.fetch(type.to_s, nil)
            source_class&.new(controller)
          end

          def initialize(controller)
            @controller = controller
          end

          private

          attr_reader :controller
        end

        class JobSearchSource < BuiltInSearchSource
          def search_rows(query:, user:, limit:) = controller.send(:job_search_rows, query, limit)
          def row_id_key = :job_id
          def filtered_scope(ids:, tree:, user:) = Syrus::Host::JobFilter.from_tree(tree, user: user).apply(Syrus::Host::JobRecord.visible_to(user).where(id: ids))
          def result_json(row:, user:) = controller.send(:job_result_json, row)
        end

        class EpicSearchSource < BuiltInSearchSource
          def search_rows(query:, user:, limit:) = controller.send(:epic_search_rows, query, limit)
          def row_id_key = :epic_id
          def filtered_scope(ids:, tree:, user:) = Syrus::Host::EpicFilter.from_tree(tree, user: user).apply(Syrus::Host::Epic.accessible_to(user).where(id: ids))
          def result_json(row:, user:) = controller.send(:epic_result_json, row)
        end

        class ChatSearchSource < BuiltInSearchSource
          def search_rows(query:, user:, limit:) = controller.send(:chat_search_rows, query, limit)
          def row_id_key = :chat_message_id

          def filtered_scope(ids:, tree:, user:)
            Syrus::Host::Filters::Compiler.call(
              Syrus::Host::Filters::Ast.parse(tree),
              scope: Syrus::Host::ChatMessageRecord
                .active
                .joins(chat_session: :chat_participants)
                .merge(Syrus::Host::ChatSessionRecord.active)
                .where(chat_participants: { user_id: user.id, hidden_at: nil }, id: ids)
                .distinct,
              user: user,
              subject: :chat_message
            )
          end

          def result_json(row:, user:) = controller.send(:chat_result_json, row)
        end

        class RepositorySearchSource < BuiltInSearchSource
          def search_rows(query:, user:, limit:) = controller.send(:repository_search_rows, query, limit)
          def row_id_key = :repository_id

          def filtered_scope(ids:, tree:, user:)
            Syrus::Host::Filters::Compiler.call(
              Syrus::Host::Filters::Ast.parse(tree),
              scope: Syrus::Host::RepositoryRecord.accessible_to(user).where(id: ids),
              user: user,
              subject: :repository
            )
          end

          def result_json(row:, user:) = controller.send(:repository_result_json, row)
        end

        BuiltInSearchSource::SOURCES.replace(
          "job" => JobSearchSource,
          "epic" => EpicSearchSource,
          "chat" => ChatSearchSource,
          "repository" => RepositorySearchSource
        )
      end
    end
  end
end
