require "rails_helper"
require "aws-sdk-s3"

RSpec.describe BuildCache::ClearRequest do
  around do |example|
    old_bucket = ENV["SCCACHE_BUCKET"]
    ENV["SCCACHE_BUCKET"] = "syrus-build-cache-test"
    example.run
  ensure
    ENV["SCCACHE_BUCKET"] = old_bucket
    BuildCache::Client.client_factory = nil
  end

  let(:user) { Factories.user }
  let(:clears) { AdminAction.where(action: "build_cache_clear") }

  def stub_s3(objects: [])
    s3 = Aws::S3::Client.new(stub_responses: true, region: "auto")
    s3.stub_responses(:list_objects_v2, { is_truncated: false, contents: objects })
    s3.stub_responses(:delete_objects, {})
    BuildCache::Client.client_factory = -> { s3 }
    s3
  end

  it "is invalid without a reason" do
    request = described_class.new(user: user, scope: "full", reason: "")

    expect(request).not_to be_valid
    expect(request.errors[:reason]).to be_present
  end

  it "is invalid with an unknown scope" do
    request = described_class.new(user: user, scope: "bogus", reason: "cleanup")

    expect(request).not_to be_valid
    expect(request.errors[:scope]).to be_present
  end

  it "requires a positive older_than_days for a partial scope" do
    request = described_class.new(user: user, scope: "partial", reason: "cleanup")

    expect(request).not_to be_valid
    expect(request.errors[:older_than_days]).to be_present
  end

  it "clears older_than_days for a full scope even if supplied" do
    request = described_class.new(user: user, scope: "full", older_than_days: 30, reason: "cleanup")
    request.valid?

    expect(request.older_than_days).to be_nil
  end

  it "is invalid when the build cache bucket is not configured" do
    ENV["SCCACHE_BUCKET"] = nil
    request = described_class.new(user: user, scope: "full", reason: "cleanup")

    expect(request).not_to be_valid
    expect(request.errors[:base]).to be_present
    ENV["SCCACHE_BUCKET"] = "syrus-build-cache-test"
    expect(request).to be_valid
  end

  it "allows an audited host-local Xcode clear without an S3 bucket" do
    ENV["SCCACHE_BUCKET"] = nil
    request = described_class.create!(user: user, scope: "xcode_local", reason: "toolchain cache corruption")

    expect {
      expect(request.confirm!(user: user)).to be(true)
    }.to have_enqueued_job(BuildCache::XcodeCompilerCas::MaintenanceJob)
      .with("fan_out_clear", "toolchain cache corruption", user.id, request.id)

    expect(request.reload.result).to include("deleted_count" => 0, "bytes_freed" => 0)
    expect(clears.sole.params).to include("scope" => "xcode_local", "reason" => "toolchain cache corruption")
  end

  it "rejects a new request while one is already pending" do
    first = described_class.create!(user: user, scope: "full", reason: "first")
    second = described_class.new(user: user, scope: "full", reason: "second")

    expect(second).not_to be_valid
    expect(second.errors[:base]).to be_present
    first.cancel!
    expect(second).to be_valid
  end

  it "enforces one pending request at the database level" do
    conflicting = described_class.new(user: user, scope: "full", reason: "racing request")
    expect(conflicting).to be_valid
    described_class.create!(user: user, scope: "full", reason: "first")

    expect { conflicting.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
    expect(described_class.pending.count).to eq(1)
  end

  it "releases the database uniqueness key when a request leaves pending" do
    first = described_class.create!(user: user, scope: "full", reason: "first")
    first.cancel!

    expect(first.reload.pending_uniqueness_key).to be_nil
    expect { described_class.create!(user: user, scope: "full", reason: "second") }
      .to change(described_class.pending, :count).by(1)
  end

  describe "#confirm!" do
    it "executes a full clear, records the result, and logs an AdminAction" do
      stub_s3(objects: [ { key: "a", size: 100, last_modified: 3.days.ago } ])
      request = described_class.create!(user: user, scope: "full", reason: "cleanup")

      expect {
        expect(request.confirm!(user: user)).to be(true)
      }.to change(clears, :count).by(1)

      expect(request.reload.state).to eq("confirmed")
      expect(request.confirmed_at).to be_present
      expect(request.result).to include("deleted_count" => 1, "bytes_freed" => 100, "truncated" => false, "delete_error_count" => 0)

      action = clears.sole
      expect(action.action).to eq("build_cache_clear")
      expect(action.params["reason"]).to eq("cleanup")
      expect(action.params["deleted_count"]).to eq(1)
      expect(action.params["delete_error_count"]).to eq(0)
    end

    it "executes a partial clear scoped to older_than_days" do
      stub_s3(objects: [
        { key: "old", size: 100, last_modified: 10.days.ago },
        { key: "new", size: 200, last_modified: 1.hour.ago }
      ])
      request = described_class.create!(user: user, scope: "partial", older_than_days: 5, reason: "trim")

      request.confirm!(user: user)

      expect(request.reload.result).to include("deleted_count" => 1, "bytes_freed" => 100, "truncated" => false, "delete_error_count" => 0)
    end

    it "records partial delete errors without overstating the cleared objects" do
      s3 = stub_s3(objects: [
        { key: "ok", size: 100, last_modified: 10.days.ago },
        { key: "locked", size: 200, last_modified: 10.days.ago }
      ])
      s3.stub_responses(:delete_objects, {
        errors: [
          { key: "locked", code: "AccessDenied", message: "access denied" }
        ]
      })
      request = described_class.create!(user: user, scope: "full", reason: "cleanup")

      request.confirm!(user: user)

      expect(request.reload.result).to include("deleted_count" => 1, "bytes_freed" => 100, "truncated" => false, "delete_error_count" => 1)
      expect(clears.sole.params["delete_error_count"]).to eq(1)
    end

    # Regression: confirm! checked `pending?` on the caller's in-memory copy
    # and ran the clear unguarded. Two confirms (a double click, two admins)
    # both ran the destructive clear and wrote two audit rows, and a confirm
    # loaded before another request cancelled it still cleared the bucket.
    it "runs the clear once when two confirms race" do
      s3 = stub_s3(objects: [ { key: "a", size: 100, last_modified: 3.days.ago } ])
      request = described_class.create!(user: user, scope: "full", reason: "cleanup")
      racer = described_class.find(request.id)
      attempts = 0
      s3.stub_responses(:delete_objects, ->(_context) {
        attempts += 1
        expect(racer.confirm!(user: user)).to be(false) if attempts == 1
        {}
      })

      expect(request.confirm!(user: user)).to be(true)

      expect(attempts).to eq(1)
      expect(clears.count).to eq(1)
      expect(request.reload.state).to eq("confirmed")
    end

    it "does not clear a request another caller cancelled after it was loaded" do
      s3 = stub_s3(objects: [ { key: "a", size: 100, last_modified: 3.days.ago } ])
      request = described_class.create!(user: user, scope: "full", reason: "cleanup")
      described_class.find(request.id).cancel!

      expect(request.confirm!(user: user)).to be(false)
      expect(clears).to be_empty
      expect(s3.api_requests.pluck(:operation_name)).not_to include(:delete_objects)
      expect(request.reload.state).to eq("cancelled")
    end

    it "leaves the request pending when the clear fails" do
      stub_s3.stub_responses(:list_objects_v2, "AccessDenied")
      request = described_class.create!(user: user, scope: "full", reason: "cleanup")

      expect { request.confirm!(user: user) }.to raise_error(Aws::S3::Errors::ServiceError)
      expect(request.reload.state).to eq("pending")
    end

    it "does nothing and returns false when the request is not pending" do
      s3 = stub_s3(objects: [ { key: "a", size: 100, last_modified: 3.days.ago } ])
      request = described_class.create!(user: user, scope: "full", reason: "cleanup")
      request.cancel!

      expect(request.confirm!(user: user)).to be(false)
      expect(clears).to be_empty
      expect(s3.api_requests.pluck(:operation_name)).not_to include(:delete_objects)
    end
  end

  describe "#cancel!" do
    it "cancels a pending request" do
      request = described_class.create!(user: user, scope: "full", reason: "cleanup")

      expect(request.cancel!).to be_truthy
      expect(request.reload.state).to eq("cancelled")
      expect(request.cancelled_at).to be_present
    end

    it "returns false for a non-pending request" do
      request = described_class.create!(user: user, scope: "full", reason: "cleanup")
      request.cancel!

      expect(request.cancel!).to be(false)
    end
  end
end
