# A consumed submission stays consumed even if its resulting theme is deleted.
class ThemeActionReceipt < ApplicationRecord
  def self.for_submission(user, key)
    return unless key.is_a?(String) && key.match?(/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/)

    new(submission_digest: Digest::SHA256.hexdigest([ user.id, key ].to_json))
  end
end
