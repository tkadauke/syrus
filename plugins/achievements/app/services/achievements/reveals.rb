module Achievements
  # What a user may see and do with unlocks. Visibility: every instance unlock
  # plus the user's own user unlocks; another user's unlock is indistinguishable
  # from one that does not exist. No operation here creates, deletes, or edits
  # an Unlock -- only per-user acknowledgments move.
  class Reveals
    class NotFound < StandardError; end

    EVIDENCE_SUBJECTS = {
      "job" => ->(user) { ::Job.visible_to(user) },
      "epic" => ->(user) { ::Epic.accessible_to(user) }
    }.freeze

    CONFIRM_RESET_ALL = "reset_all_acknowledgments".freeze

    def initialize(user, registry: Achievements::Registry.default)
      @user = user
      @registry = registry
    end

    def visible_unlocks
      Unlock.where(scope: "instance").or(Unlock.where(scope: "user", user_id: @user.id)).order(:unlocked_at, :id)
    end

    # Unlocks the user has not yet acknowledged, oldest first, limited to
    # definitions that still exist. Historical unlocks are silent: they are
    # pending only for a user who explicitly replayed them.
    def pending
      acknowledged = Acknowledgment.where(user_id: @user.id).select(:unlock_id)
      replayed = Replay.where(user_id: @user.id).select(:unlock_id)
      unacknowledged = visible_unlocks.where.not(id: acknowledged)
      known(unacknowledged.live.or(unacknowledged.historical.where(id: replayed)))
    end

    def replayed_unlock_ids = @replayed_unlock_ids ||= Replay.where(user_id: @user.id).pluck(:unlock_id).to_set

    def listing
      listing_for(visible_unlocks)
    end

    def personal_listing(profile_user_id)
      listing_for(Unlock.where(scope: "user", user_id: profile_user_id).order(:unlocked_at, :id),
        acknowledgments: profile_user_id.to_i == @user.id)
    end

    def instance_listing
      listing_for(Unlock.where(scope: "instance").order(:unlocked_at, :id))
    end

    def instance_locked
      unlocked = Unlock.where(scope: "instance").pluck(:definition_key).to_set
      @registry.definitions.select(&:instance_scoped?).reject { |definition| unlocked.include?(definition.key) }
    end

    def listing_for(relation, acknowledgments: true)
      unlocks = known(relation)
      return unlocks.map { |unlock| [ unlock, nil ] } unless acknowledgments

      acknowledged_at = Acknowledgment.where(user_id: @user.id, unlock_id: unlocks.map(&:id)).pluck(:unlock_id, :acknowledged_at).to_h
      unlocks.map { |unlock| [ unlock, acknowledged_at[unlock.id] ] }
    end

    # Registry definitions this user has not unlocked (an instance definition
    # unlocked by anyone counts as unlocked). Hidden ones are reduced to their
    # scope: key, category, rarity, and copy would spoil them.
    def locked
      unlocked = visible_unlocks.pluck(:definition_key).to_set
      @registry.definitions.reject { |definition| unlocked.include?(definition.key) }
    end

    # Pending reveals about one Job or Epic the user is looking at. Anything the
    # user cannot access yields nothing, so the filter cannot confirm that an
    # inaccessible record is the subject of a milestone.
    def pending_for_subject(type, id)
      type = type.to_s
      return [] unless EVIDENCE_SUBJECTS.key?(type) && subject_accessible?(type, id.to_i)

      pending.select { |unlock| unlock.subject_type == type && unlock.subject_id == id.to_i }
    end

    # unlock id => { kind:, id:, slug: } for unlocks whose subject the user may
    # open. A subject that is gone or not accessible produces no entry.
    def evidence_links(unlocks)
      unlocks.group_by(&:subject_type).flat_map do |type, group|
        next [] unless EVIDENCE_SUBJECTS.key?(type)

        ids = group.filter_map(&:subject_id).uniq
        records = EVIDENCE_SUBJECTS.fetch(type).call(@user).where(id: ids).index_by(&:id)
        group.filter_map do |unlock|
          record = records[unlock.subject_id]
          [ unlock.id, { kind: type, id: record.id, slug: record.slug } ] if record
        end
      end.to_h
    end

    def acknowledge!(unlock_id)
      unlock = find!(unlock_id)
      unlock.acknowledge!(@user.id)
      Replay.where(unlock_id: unlock.id, user_id: @user.id).delete_all
      @replayed_unlock_ids = nil
      unlock
    end

    # Make one reveal pending again for this user only. For a historical
    # unlock, which has no acknowledgments to clear, this is the single place a
    # reveal is ever created, and only for the requester.
    def replay!(unlock_id)
      unlock = find!(unlock_id)
      Acknowledgment.where(unlock_id: unlock.id, user_id: @user.id).delete_all
      unlock.replays.create_or_find_by!(user_id: @user.id) if unlock.historical?
      @replayed_unlock_ids = nil
      unlock
    end

    def reset_own!
      @replayed_unlock_ids = nil
      Replay.where(user_id: @user.id).delete_all
      Acknowledgment.where(user_id: @user.id).delete_all
    end

    # Everyone's acknowledgments. The caller proves intent with the confirmation
    # token and must already have authorized the user as an admin.
    def self.reset_all!(confirmation:)
      raise ArgumentError, "confirmation required" unless confirmation == CONFIRM_RESET_ALL

      Replay.delete_all
      Acknowledgment.delete_all
    end

    def definition_for(unlock) = @registry.find(unlock.definition_key)

    private

    def subject_accessible?(type, id)
      EVIDENCE_SUBJECTS.fetch(type).call(@user).where(id: id).exists?
    end

    def known(relation) = relation.select { |unlock| @registry.find(unlock.definition_key) }

    def find!(unlock_id)
      unlock = visible_unlocks.find_by(id: unlock_id)
      raise NotFound unless unlock && definition_for(unlock)

      unlock
    end
  end
end
