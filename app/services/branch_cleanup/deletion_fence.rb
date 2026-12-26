module BranchCleanup
  # Serializes a remote deletion with every operation that makes a Job branch
  # necessary. The row lock protects the claim transition; the durable claim
  # covers the interval in which the GitHub request runs without that lock.
  class DeletionFence
    class UnexpectedBranchHead < StandardError; end

    CLAIM_TIMEOUT = 5.minutes
    WAIT_INTERVAL = 0.05

    def self.delete!(job:, client:, repository: job.repository, now: Time.current)
      claimed = claim(job:, client:, now:)
      return false unless claimed

      deleted = client.delete_branch(repository.slug, job.branch_name)
      deleted
    rescue Octokit::NotFound
      deleted = true
    ensure
      resolve(job:, deleted: !!deleted, now:) if claimed
    end

    def self.claim(job:, client:, now: Time.current)
      job.with_lock do
        recover_stale_claim!(job:, client:, now:)
        return false if job.branch_deletion_claimed_at.present?
        sha = job.head_sha.presence ||
          client.branch_head_sha(job.repository.slug, job.branch_name).presence
        return false unless sha

        job.update_columns(
          branch_deletion_claimed_at: now,
          branch_deletion_claimed_sha: sha
        )
        true
      end
    end

    def self.resolve(job:, deleted:, now: Time.current)
      job.with_lock do
        job.update_columns(
          branch_deleted_at: (deleted ? now : job.branch_deleted_at),
          branch_deleted_sha: (deleted ? job.branch_deletion_claimed_sha : job.branch_deleted_sha),
          branch_deletion_claimed_at: nil,
          branch_deletion_claimed_sha: nil
        )
      end
    end

    # A need-creator waits for an in-flight deletion, then recreates a ref
    # deleted by that operation before it exposes the new work as runnable.
    def self.ensure_present!(job:, client: nil, now: -> { Time.current })
      loop do
        outcome = job.with_lock do
          if stale_claim?(job, now: now.call)
            client ||= GithubClient.for(repository: job.repository, user: job.user)
            recover_stale_claim!(job:, client:, now: now.call)
          end
          next :wait if job.branch_deletion_claimed_at.present?
          next :ready if job.branch_deleted_at.blank? || job.branch_name.blank?

          client ||= GithubClient.for(repository: job.repository, user: job.user)
          sha = job.head_sha.presence || job.branch_deleted_sha.presence
          raise "cannot restore #{job.branch_name}: recorded head SHA is unavailable" unless sha

          client.create_branch_at_sha(job.repository.slug, job.branch_name, sha)
          job.update_columns(branch_deleted_at: nil, branch_deleted_sha: nil)
          :restored
        rescue Octokit::UnprocessableEntity
          # A concurrent GitHub actor may already have recreated the ref.
          expected_sha = job.head_sha.presence || job.branch_deleted_sha.presence
          remote_sha = client.branch_head_sha(job.repository.slug, job.branch_name)
          raise UnexpectedBranchHead,
            "cannot restore #{job.branch_name}: expected #{expected_sha}, found #{remote_sha}" unless remote_sha == expected_sha

          job.update_columns(branch_deleted_at: nil, branch_deleted_sha: nil)
          :restored
        end

        return outcome unless outcome == :wait

        sleep WAIT_INTERVAL
      end
    end

    def self.recover_stale_claim!(job:, client:, now: Time.current)
      return false unless stale_claim?(job, now:)

      remote_sha = client.branch_head_sha(job.repository.slug, job.branch_name)
      claimed_sha = job.branch_deletion_claimed_sha
      if remote_sha.present? && remote_sha != claimed_sha
        raise UnexpectedBranchHead,
          "cannot recover deletion claim for #{job.branch_name}: expected #{claimed_sha}, found #{remote_sha}"
      end

      job.update_columns(
        branch_deleted_at: (remote_sha.blank? ? now : job.branch_deleted_at),
        branch_deleted_sha: (remote_sha.blank? ? job.branch_deletion_claimed_sha : job.branch_deleted_sha),
        branch_deletion_claimed_at: nil,
        branch_deletion_claimed_sha: nil
      )
      true
    rescue Octokit::NotFound
      job.update_columns(
        branch_deleted_at: now,
        branch_deleted_sha: job.branch_deletion_claimed_sha,
        branch_deletion_claimed_at: nil,
        branch_deletion_claimed_sha: nil
      )
      true
    end

    def self.stale_claim?(job, now: Time.current)
      job.branch_deletion_claimed_at&.<=(CLAIM_TIMEOUT.ago(now)) || false
    end
  end
end
