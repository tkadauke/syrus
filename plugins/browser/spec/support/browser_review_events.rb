RSpec.shared_context "browser review events" do
  let(:review_broadcasts) { ActionCable.server.pubsub.broadcasts(JobChannel.stream_name(run.job_id)) }
  let!(:prior_broadcast_count) { review_broadcasts.size }

  def review_events
    review_broadcasts.drop(prior_broadcast_count).map { |data| JSON.parse(data, symbolize_names: true) }
      .select { |event| event[:type] == "review_finding.recorded" && event.dig(:payload, :run_id) == run.id }
  end

  def expect_visual_finding(**fields)
    expect(review_events).to include(include(
      job_id: run.job_id, resource: "workflow", id: run.workflow_id, changed: include("visual.iterations"),
      payload: include(workflow_id: run.workflow_id, step_id: run.step_id, run_id: run.id,
                       review_kind: "visual", iteration: run.step.iteration, **fields)
    ))
  end
end
