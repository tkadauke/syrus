module Api
  module V1
    module App
      class SearchController < Syrus::Host::AppController
        COMMON_FILTER_FIELDS = %w[repository_id created_at updated_at].freeze
        DEFAULT_LIMIT = 30
        MAX_LIMIT = 100

        def self.search_source_providers = GlobalSearch::Query.search_source_providers
        def self.types = GlobalSearch::Query.types
        def self.filter_subjects = GlobalSearch::Query.filter_subjects
        def self.type_options = GlobalSearch::Query.type_options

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

          payload = {
            results: search.results(query, selected_types, search_limit),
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

        def search
          @search ||= GlobalSearch::Query.new(user: Syrus::Host::Current.user, filter: active_filter_tree)
        end

        def types = self.class.types
        def filter_subjects = self.class.filter_subjects
        def type_options = self.class.type_options

        def filter_schema(selected_types)
          if selected_types.length == 1
            Syrus::Host::Filters::Schema.for(subject: filter_subjects.fetch(selected_types.first), user: Syrus::Host::Current.user)
          else
            COMMON_FILTER_FIELDS.map { |field| Syrus::Host::Filters::Schema.chip_for(field, user: Syrus::Host::Current.user, subject: :job) }
          end
        end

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
      end
    end
  end
end
