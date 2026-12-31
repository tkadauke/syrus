module Navigation
  # Resolution is independent of whichever provider discovered the record.
  class Records
    include Syrus::Host::Navigation

    def self.navigation
      { key: "records", resolveOnly: true, owns: %w[slug:JOB slug:EPIC slug:CHAT repository],
        categories: %w[jobs epics chats], anchorParam: "message_id",
        routes: %w[/jobs/:id /epics/:id /chats/:id /repositories/:id] }
    end

    def self.resolve(ids, context)
      new(ids.first(context.limit), context).resolve
    end

    def initialize(ids, context)
      @user = context.user
      @numbers = ids.filter_map do |id|
        namespace, _, number = id.rpartition(":")
        [ namespace, number.to_i ] if number.match?(/\A[1-9]\d{0,18}\z/)
      end.group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
    end

    def resolve
      jobs + epics + chats + repositories
    end

    private

    def jobs
      return [] unless @numbers.key?("slug:JOB")

      Job.visible_to(@user).includes(:repository).where(id: @numbers["slug:JOB"]).map do |job|
        target("slug:JOB:#{job.id}", "jobs", SlugRefs::Types::Job.web_path(job), job.title, job.repository, job.slug)
      end
    end

    def epics
      return [] unless @numbers.key?("slug:EPIC")

      Epic.accessible_to(@user).includes(:repository).where(number: @numbers["slug:EPIC"]).map do |epic|
        target("slug:EPIC:#{epic.number}", "epics", SlugRefs::Types::Epic.web_path(epic), epic.title, epic.repository, epic.slug)
      end
    end

    def chats
      return [] unless @numbers.key?("slug:CHAT")

      @user.accessible_chat_sessions.active.where(chat_participants: { hidden_at: nil })
        .where(id: @numbers["slug:CHAT"]).map do |chat|
        target("slug:CHAT:#{chat.id}", "chats", SlugRefs::Types::Chat.web_path(chat), chat.title, nil, "CHAT-#{chat.id}")
      end
    end

    def repositories
      return [] unless @numbers.key?("repository")

      Repository.accessible_to(@user).where(id: @numbers["repository"]).map do |repo|
        target("repository:#{repo.id}", "all", "/repositories/#{repo.id}", repo.slug, repo, nil)
      end
    end

    def target(id, category, url, title, repository, slug)
      parent = I18n.t("navigation_records.#{category}")
      breadcrumbs = [ parent ]
      breadcrumbs << repository.slug if repository && repository.slug != title
      { id:, category:, url:, title: title.presence || slug, slug:, repositoryId: repository&.id,
        repository: repository&.slug, breadcrumbs: }
    end
  end
end
