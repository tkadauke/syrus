require "rails_helper"

RSpec.describe SyrusCoverage::HitMapTtlPruneJob do
  include ActiveSupport::Testing::TimeHelpers

  def workflow_with_hit_map(age:)
    workflow = Factories.job.workflows.first
    travel_to(age.ago) { SyrusCoverage::HitMap.store!(workflow, { "app/a.rb" => { "1" => 1 } }) }
    workflow
  end

  it "purges hit maps older than the TTL and keeps newer ones" do
    old = workflow_with_hit_map(age: (described_class::TTL_DAYS + 1).days)
    fresh = workflow_with_hit_map(age: 1.day)

    described_class.perform_now

    expect(SyrusCoverage::HitMap.attached_for?(old)).to be(false)
    expect(SyrusCoverage::HitMap.attached_for?(fresh)).to be(true)
  end

  # Legacy attachments predate the plugin storage API.
  def expired_legacy_map
    workflow = Factories.job.workflows.first
    blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new("x"), filename: "coverage_hit_map.json.gz")
    ActiveStorage::Attachment.create!(
      name: "coverage_hit_map", record_type: "Workflow", record_id: workflow.id, blob: blob,
      created_at: (described_class::TTL_DAYS + 1).days.ago
    )

    [ workflow, blob ]
  end

  it "also expires a hit map attached to the Workflow itself before the plugin owned storage" do
    workflow, = expired_legacy_map

    described_class.perform_now

    expect(SyrusCoverage::HitMap.legacy_attachment_for(workflow)).to be_nil
  end

  it "is a no-op when nothing is past the TTL" do
    fresh = workflow_with_hit_map(age: 1.hour)

    described_class.perform_now

    expect(SyrusCoverage::HitMap.attached_for?(fresh)).to be(true)
  end

  it "logs a warning and continues when a purge raises" do
    maps = 2.times.map { expired_legacy_map }
    failed_key = nil
    service = ActiveStorage::Blob.service
    allow(service).to receive(:delete).and_wrap_original do |original, key|
      if !failed_key && maps.any? { |_, blob| blob.key == key }
        failed_key = key
        raise Errno::ECONNREFUSED
      end
      original.call(key)
    end
    allow(Rails.logger).to receive(:warn).and_call_original

    described_class.perform_now

    failed, purged = maps.partition { |_, blob| blob.key == failed_key }
    expect(Rails.logger).to have_received(:warn).with(a_string_including(described_class.name, failed.sole.first.id.to_s))
    expect(service.exist?(purged.sole.last.key)).to be(false)
  end
end
