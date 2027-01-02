module Navigation
  # Reverse lookup produces candidates only. The registered owner must
  # resolve the identity and confirm the concrete destination under live access.
  class Visit
    def initialize(catalog, params)
      @catalog = catalog
      @route = params[:navigation_route]
      @id = params[:id]
      @owner = params[:owner]
      @foreground = params[:foreground] == true
    end

    def record
      return unless Target.safe_path?(@route)
      return unless @foreground || @id
      return if @id && (!@owner.present? || @catalog.owner(@id)&.id != @owner)

      target = destination(unique: false)
      return unless target

      target = target.except(:parentId) unless @catalog.owner(target[:parentId])
      NavigationUsage.record(@catalog.user, target, explicit: @id.present?, foreground: @foreground)
    end

    def destination(unique: true)
      return unless Target.safe_path?(@route)

      ids = @id ? [ @id ] : candidates
      resolved = Dispatch.new(@catalog, limit: Dispatch::MAX).resolve(ids)
      matches = resolved[:targets].select { |row| normalized(row[:url]) == normalized(@route) }
      matches.first if !unique || (matches.one? && !resolved[:failed])
    end

    private

    def normalized(path)
      path.split("#").first.sub(%r{\A/jobs/JOB-}i, "/jobs/").sub(%r{\A/epics/EPIC-}i, "/epics/")
    end

    def candidates
      if (folder = @route[/\?smart_folder_id=([1-9]\d{0,18})\z/, 1])
        return [ folder_id(folder) ].compact
      end

      entries = @catalog.entries
      # A selector only suggests candidate IDs. Dispatch verifies the live
      # record, repository and tab, then record checks the exact resolved URL.
      if (match = %r{\A/repositories/[1-9]\d{0,18}/plugin/([\w-]+)\?([a-z][a-z0-9_]*_id)=([1-9]\d{0,18})\z}.match(@route))
        return entries.flat_map do |entry|
          next [] unless entry.descriptor[:recordSelector] == { tab: match[1], param: match[2] }

          entry.namespaces.grep(/\Aentity:/).map { |namespace| "#{namespace}:#{match[3]}" }
        end
      end

      page = entries.filter_map { |entry| entry.descriptor[:pageIds]&.[](@route) }.first
      return [ page ] if page

      matching = entries.select { |entry| Target.authorized_route?(@route, entry.routes) }
      ids = []
      if matching.any? { |entry| entry.provider == Contexts }
        ids << Contexts.identity_for_route(normalized(@route), @catalog)
      end
      key = @route.split("?").first.split("/").last
      return [] unless key && Catalog::PART.match?(key)

      matching.each do |entry|
        entry.namespaces.each do |namespace|
          if (paths = entry.descriptor[:slugPaths])
            route = paths[namespace.delete_prefix("slug:")]
            next unless route && Target.authorized_route?(@route, [ route ])
          end
          next unless namespace.start_with?("slug:", "entity:") || namespace == "repository"

          number = namespace.start_with?("slug:") ? key.delete_prefix("#{namespace.delete_prefix('slug:')}-") : key
          ids << "#{namespace}:#{number}"
        end
      end
      ids.compact.uniq
    end

    def folder_id(id)
      folder = SmartFolder.where(user_id: [ nil, @catalog.user.id ]).find_by(id:) or return
      repo = @route[%r{\A/repositories/([1-9]\d{0,18})/}, 1]
      scope = repo ? "repo.#{repo}" : "global"
      if folder.builtin?
        key = folder.builtin_key or return
        Syrus::Host::Navigation.folder(folder.subject_type, key, scope:)
      else
        Syrus::Host::Navigation.personal_folder(folder.subject_type, folder.id, scope:)
      end
    end
  end
end
