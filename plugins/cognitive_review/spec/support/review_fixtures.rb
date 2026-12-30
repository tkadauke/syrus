module CognitiveReviewFixtures
  def submit_note(run:, diff_review_version:, state: "open", **attributes)
    note = CognitiveReview::Note.upsert_from_submission!(run:, diff_review_version:, attributes:)
    case state
    when "acknowledged" then note.acknowledge!(user: run.job.user)
    when "discussed" then note.start_discussion!(user: run.job.user)
    when "dismissed" then note.update!(state: state)
    when "open" then nil
    else raise ArgumentError, state
    end
    note
  end

  def review_comment(job:, state: "draft", **attributes)
    comment = job.diff_review_comments.create!(**attributes)
    case state
    when "submitted" then comment.submit!
    when "resolved" then comment.resolve!
    when "superseded" then comment.supersede!
    when "draft" then nil
    else raise ArgumentError, state
    end
    comment
  end

  def retry_review_run(job)
    workflow = Workflows::Retry.instantiate(job: job, agent_provider: job.agent_provider)
    step = workflow.steps.find_by!(kind: "post_implementation_review")
    Factories.run(job:, step:, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
  end
end
