module Incidents
  class SmartFolders
    SUBJECT = "incident"

    def self.condition(field, value)
      { "field" => field, "op" => "is", "value" => value }
    end

    ACTIVE = condition("state", "active").freeze
    BUILTINS = [
      [ "all", "All incidents" ],
      [ "active", "Active", ACTIVE ],
      [ "critical", "Critical", ACTIVE, { "or" => %w[L1 L2].map { |level| condition("level", level) } } ],
      [ "mine", "My incidents", condition("responder", "me") ],
      [ "scheduled", "Scheduled", condition("state", "scheduled") ],
      [ "awaiting_review", "Awaiting review", condition("state", "resolved") ],
      [ "open_follow_ups", "Open follow-ups", condition("open_follow_up", "true") ],
      [ "recurring", "Recurring", condition("recurring", "true") ],
      [ "completed", "Completed", condition("state", "completed") ]
    ].map do |key, name, *conditions|
      { key: "incidents_#{key}", name: name, visibility: :always,
        filter_bar_preset: conditions.any?, filter: { "and" => conditions } }
    end.freeze

    def self.install_into(scope)
      scope.effect("incident smart folders") do
        Syrus::Host::SmartFolder.register_subject!(
          SUBJECT, builtins: BUILTINS, label: "Incidents", effective_filter_contract: :smart_folder_resolution,
          path: ->(repository_id: nil, **query) {
            base = repository_id ? "/repositories/#{repository_id}/plugin/incidents" : "/incidents"
            query.empty? ? base : "#{base}?#{query.to_query}"
          }
        )
      end
    end

    attr_reader :filter

    def initialize(user, params, scope, policy, repository_id: nil)
      @user, @scope, @repository_id = user, scope, repository_id
      # The controller has already authorized the tab through Policy#for_repository.
      @policy = repository_id ? Policy.new(user, delegated_repository_ids: [ repository_id ]) : policy
      @facts = SearchFacts.new(user, @policy)
      Syrus::Host::SmartFolder.ensure_builtins_for_subject!(SUBJECT)
      @active = Syrus::Host::SmartFolderNavigation.active_folder(subject: SUBJECT, user: user, params: params)
      @active ||= Syrus::Host::SmartFolder.builtins(SUBJECT).first unless params.key?(:q)
      resolution = Syrus::Host::Filters::SmartFolderResolution.call(
        filter_class: SearchFilter, subject: SUBJECT, params: params, active_smart_folder: @active, user: user
      )
      @filter = SearchFilter.new(resolution.filter.to_h, user: user, facts: @facts)
    end

    def controls
      folders = Syrus::Host::SmartFolderNavigation.new(
        subject: SUBJECT, user: @user, active_folder: @active, base_scope: @scope.canonical,
        path_context: { repository_id: @repository_id }, filter_class: SearchFilter, count_provider: method(:count)
      ).folders
      folders.each { |row| row[:name] = label(row[:i18n_key]) if row[:i18n_key] }
      { filter: filter.to_h, filter_schema: schema, active_smart_folder_id: @active&.id, smart_folders: folders,
        saved_folder_heading: I18n.t("incidents.my_folders") }
    end

    private

    def label(key) = I18n.t("incidents.folders.#{key}")

    def count(folder)
      query = SearchFilter.new(folder.filter, user: @user, facts: @facts)
      total = query.capped_count(query.apply(query.list_scope(@scope)))
      { count: total, count_capped: total >= Syrus::Host::SmartFolder::COUNT_CAP }
    rescue ArgumentError, KeyError
      # A stale personal filter must not break navigation for every list.
      { count: 0, count_capped: false }
    end

    def schema
      fields = Syrus::Host::Filters::Schema.for(subject: :incident, user: @user).index_by { |chip| chip.fetch("field") }
      %w[created_at updated_at].each { |field| fields.fetch(field)["label"] = I18n.t("incidents.filters.#{field}") }
      fields.fetch("smart_folder_preset").fetch("values").each { |item| item["label"] = label(item.fetch("value")) }
      options = @policy.repositories.map { |repo| { value: repo.id, label: repo.slug } }.sort_by { |opt| opt[:label] }
      fields.fetch("repository_id")["scoped_options"] = options
      fields.fetch("responder").merge!("typeahead" => true, "scoped_options" => SearchFilter::ResponderKey.options(@scope.canonical))
      fields.values
    end
  end
end
