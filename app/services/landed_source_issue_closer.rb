class LandedSourceIssueCloser
  def self.call(...) = new(...).call

  def initialize(client:, job:, comment:, log: nil)
    @client = client
    @job = job
    @comment = comment
    @log = log
  end

  def call
    return :ineligible unless job.issue? && job.issue_number.present? && !job.investigation?

    issue = client.fetch_issue(job.repository.slug, job.issue_number)
    unless issue.state.to_s == "open"
      record_closed!
      return :already_closed
    end

    client.add_issue_comment(job.repository.slug, job.issue_number, comment)
    client.close_issue(job.repository.slug, job.issue_number)
    record_closed!
    :closed
  rescue Octokit::TooManyRequests, Octokit::Error => e
    log&.call(
      "merge_train: cleanup could not close source issue ##{job.issue_number}: #{e.class}: #{e.message}",
      kind: "system"
    )
    :failed
  end

  private

  attr_reader :client, :job, :comment, :log

  def record_closed!
    job.update_column(:source_issue_closed_at, Time.current) if job.source_issue_closed_at.nil?
  end
end
