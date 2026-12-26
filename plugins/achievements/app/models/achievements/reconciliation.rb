module Achievements
  # The plugin-owned, versioned marker for historical reconciliation. One row
  # per catalog version: a completed row means that version is never
  # reconciled again (ordinary disable/re-enable included). A running row holds
  # a short lease so crashed or concurrent workers resume safely; progress is
  # tracked per definition, and every write underneath is idempotent.
  class Reconciliation < ApplicationRecord
    self.table_name = "achievements_reconciliations"

    LEASE = 15.minutes
    STATES = %w[pending running completed].freeze

    validates :catalog_version, presence: true, uniqueness: true
    validates :state, inclusion: { in: STATES }

    def self.for_version(version)
      find_by(catalog_version: version.to_s) || create!(catalog_version: version.to_s)
    rescue ActiveRecord::RecordNotUnique
      # Another worker created the marker first.
      find_by!(catalog_version: version.to_s)
    end

    def self.completed?(version) = where(catalog_version: version.to_s, state: "completed").exists?

    def completed? = state == "completed"

    def completed_key_list = Array(completed_keys)

    def skip_list = Array(skips)

    # Takes the lease unless another worker holds an unexpired one. Atomic: the
    # conditional UPDATE is what decides a race.
    def claim!(now: Time.current)
      token = SecureRandom.uuid
      claimed = self.class.where(id: id).where.not(state: "completed")
        .where("lease_expires_at IS NULL OR lease_expires_at < ?", now)
        .update_all(state: "running", lease_token: token, lease_expires_at: now + LEASE, updated_at: now)
      reload
      claimed == 1
    end

    def renew!(now: Time.current)
      fenced_update(now:, lease_expires_at: now + LEASE)
    end

    def release!(now: Time.current)
      fenced_update(now:, state: "pending", lease_token: nil, lease_expires_at: nil)
    end

    def record_progress!(key, skips_for_key, now: Time.current)
      token = lease_token
      with_lock do
        return false unless lease_held?(token, now:)

        update!(
          completed_keys: (completed_key_list | [ key ]),
          skips: skip_list.reject { |entry| entry["definition_key"] == key } + skips_for_key
        )
      end
      true
    end

    def complete!(now: Time.current)
      fenced_update(now:, state: "completed", completed_at: now, lease_token: nil, lease_expires_at: nil)
    end

    private

    def fenced_update(now:, **attributes)
      token = lease_token
      return false if token.blank?

      updated = self.class.where(id:, state: "running", lease_token: token)
        .where("lease_expires_at >= ?", now)
        .update_all(attributes.merge(updated_at: now))
      reload
      updated == 1
    end

    def lease_held?(token, now:)
      state == "running" && token.present? && lease_token == token && lease_expires_at && lease_expires_at >= now
    end
  end
end
