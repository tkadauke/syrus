module Navigation
  class Favorites
    class Conflict < StandardError; end
    class Unavailable < StandardError; end

    def initialize(catalog, &authorize_write)
      @authorize_write = authorize_write
      @user = catalog.user
      @catalog = catalog
      @records = records
      @failed = catalog.incomplete?
      @targets = resolve(@records.map(&:target_id)).index_by { |row| row[:id] }
    end

    def snapshot
      targets = visible.map { |record| @targets.fetch(record.target_id).merge(position: record.position) }
      { targets:, failed: @failed, revision: revision }
    end

    def add(id, owner)
      raise Unavailable unless @catalog.owner(id)&.id == owner && owner.present?
      target = @targets[id] || resolve([ id ]).first
      raise Unavailable unless target && target[:owner] == owner

      @targets[id] = target
      return if visible.any? { |record| record.target_id == id }
      raise Conflict if @records.any? { |record| record.target_id == id }

      persist do
        NavigationFavorite.create!(user: @user, target_id: id, owner:, position: (@records.last&.position || 0) + 1)
      end
    end

    def remove(id, expected)
      check_revision!(expected)
      record = visible.find { |item| item.target_id == id } or raise Unavailable
      remaining = visible - [ record ]
      # Closing a visible gap must never consume a reserved position.
      slots = visible.map(&:position)
      persist do
        record.destroy!
        remaining.each_with_index do |item, index|
          item.update!(position: slots[index]) if item.position != slots[index]
        end
      end
    end

    def order(ids, expected)
      check_revision!(expected)
      active = visible.index_by(&:target_id)
      raise Conflict unless ids.is_a?(Array) && ids.any? && ids.tally == active.keys.tally

      # Only explicit reordering reclaims slots. Keep displaced identities
      # after the visible list so they can still return on re-enable.
      ordered = active.values_at(*ids) + (@records - active.values)
      persist do
        NavigationFavorite.where(user: @user).update_all("position = -position")
        ordered.each_with_index do |record, index|
          raise Conflict unless record.update_columns(position: index + 1, updated_at: Time.current)
        end
      end
    end

    private

    def resolve(ids)
      ids.group_by { |id| @catalog.owner(id) }.except(nil).values.flat_map do |owned|
        owned.each_slice(Dispatch::MAX).flat_map do |batch|
          result = Dispatch.new(@catalog, limit: Dispatch::MAX).resolve(batch)
          @failed ||= result[:failed]
          result[:targets]
        end
      end
    end

    def visible
      @records.select { |record| @targets[record.target_id]&.fetch(:owner) == record.owner }
    end

    def revision
      Digest::SHA256.hexdigest(visible.map { |record| [ record.id, record.position ] }.to_json)
    end

    def check_revision!(expected)
      raise Conflict if @failed || revision != expected
    end

    def records
      NavigationFavorite.where(user: @user).order(:position).to_a
    end

    # Provider calls happen outside the lock. Compare the complete database
    # snapshot again under the owner lock, including rows invisible to clients.
    def persist
      @authorize_write&.call
      @user.with_lock(requires_new: true) do
        current = NavigationFavorite.uncached { records }
        raise Conflict unless current.map(&:attributes) == @records.map(&:attributes)
        yield
        @records = records
      end
    end
  end
end
