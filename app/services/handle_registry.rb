class HandleRegistry
  HANDLE_MAX_LENGTH = 32
  MAX_GENERATED_SUFFIX = (10**(HANDLE_MAX_LENGTH - 1)) - 1
  GenerationExhausted = Class.new(StandardError)

  class << self
    def claim!(handle:, owner:)
      Handle.create!(handle: normalize(handle), owner: owner).tap { owner.association(:handle_record).reset }
    end

    def claim_generated!(owner:, source: nil)
      return claimed_handle(owner) if Handle.exists?(owner: owner)

      base = generated_base(source || source_for(owner))
      suffix = nil
      loop do
        return Handle.create!(handle: with_suffix(base, suffix), owner: owner).tap { owner.association(:handle_record).reset }
      rescue ActiveRecord::RecordNotUnique
        return claimed_handle(owner) if Handle.exists?(owner: owner)

        suffix = next_suffix(suffix)
      rescue ActiveRecord::RecordInvalid => error
        return claimed_handle(owner) if Handle.exists?(owner: owner)
        raise unless error.record.errors.of_kind?(:handle, :taken)

        suffix = next_suffix(suffix)
      end
    end

    def rename!(owner:, handle:)
      record = Handle.find_by!(owner: owner)
      record.with_lock do
        raise ActiveRecord::RecordNotFound unless owned_by?(record, owner)

        record.update!(handle: normalize(handle))
      end
      record
    end

    def release!(owner:)
      record = Handle.find_by(owner: owner)
      record&.with_lock { record.destroy! if owned_by?(record, owner) }
      owner.association(:handle_record).reset
    end

    def retire!(owner:)
      record = Handle.find_by(owner: owner)
      record&.with_lock { record.update!(owner: nil) if owned_by?(record, owner) }
      owner.association(:handle_record).reset
      record
    end

    def normalize(value) = value.to_s.downcase.strip

    private

    def claimed_handle(owner)
      Handle.find_by!(owner: owner).tap { owner.association(:handle_record).reset }
    end

    def owned_by?(record, owner)
      record.owner_type == owner.class.polymorphic_name && record.owner_id == owner.id
    end

    def source_for(owner)
      return owner.github_handle if owner.respond_to?(:github_handle) && owner.github_handle.present?

      owner.email_address.to_s.split("@", 2).first
    end

    def generated_base(value)
      normalized = value.to_s.downcase.gsub(/[^a-z0-9_-]+/, "-").gsub(/\A[-_]+|[-_]+\z/, "")
      normalized = "user" if normalized.length < 3
      normalized.first(HANDLE_MAX_LENGTH)
    end

    def with_suffix(base, number)
      return base unless number

      suffix = "-#{number}"
      "#{base.first(HANDLE_MAX_LENGTH - suffix.length)}#{suffix}"
    end

    def next_suffix(number)
      candidate = number ? number + 1 : 2
      raise GenerationExhausted, "generated handle namespace exhausted" if candidate > MAX_GENERATED_SUFFIX

      candidate
    end
  end
end
