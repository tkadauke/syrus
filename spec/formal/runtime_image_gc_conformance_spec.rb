require "rails_helper"
require "support/synthetic_runtime_image_provider"

# Interleaving conformance for RuntimeImageGc.lean. The acquisition starts at
# the old dangerous boundary: after GC's lease observation. The real collector
# must already have revoked admission, so the real WorkerCache#acquire_image
# either had an earlier lease (and GC observes it) or rejects this acquisition
# before deletion. The assertion reads the real cache row at Service#delete.
RSpec.describe "Runtime image GC model conformance", :ci_only do
  class GcCacheEngine < RuntimeImages::WorkerCache::Engine
    def initialize = @images = {}
    def pull(reference, timeout:, auth: nil) = @images.store(reference, reference.split("@").last)
    def digests(reference) = @images.key?(reference) ? [ @images.fetch(reference) ] : []
    def labels(_reference) = {}
    def size_bytes(_reference) = 100
    def remove(reference) = @images.delete(reference)
    def disk_usage = { total_bytes: 1_000, free_bytes: 900 }
  end

  let(:provider) { SyntheticRuntimeImageProvider.new }
  let(:namespace) { RuntimeImageNamespace.create!(name: "acme/gc", owner_kind: "k", owner_ref: "1", provider_key: provider.key) }
  let(:service) { RuntimeImages::Service.new(provider: provider) }
  let(:engine) { GcCacheEngine.new }

  def publish(payload, age: 90.days)
    image = service.publish(namespace: namespace, source_kind: "dockerfile", source_ref: payload,
      platform: "linux/amd64", payload: payload, verification_state: "candidate")
    attest_runtime_image(image)
    image.update_columns(published_at: age.ago)
    image
  end

  it "never deletes the image acquired at the collector boundary" do
    image = publish("old")
    publish("new", age: 1.day)
    cache = RuntimeImages::WorkerCache.new(engine: engine, service: service, hostname: "gc-worker")
    cache.acquire(image) { nil }
    collector = RuntimeImages::Collector.new(service: service, global_window: 30.days)
    lease_observed = Queue.new
    acquisition_finished = Queue.new
    pulled = nil
    acquisition_error = nil
    deleted_while_leased = nil

    allow(collector).to receive(:leased?).and_wrap_original do |method, candidate|
      result = method.call(candidate)
      lease_observed << true
      acquisition_finished.pop
      result
    end
    allow(service).to receive(:delete).and_wrap_original do |method, candidate, **options|
      deleted_while_leased = RuntimeImageCacheEntry.where(runtime_image: candidate).any?(&:leased?)
      method.call(candidate, **options)
    end

    run_concurrent_writers([
      ->(barrier) { barrier.wait(:start); collector.call },
      lambda do |barrier|
        barrier.wait(:start)
        lease_observed.pop
        begin
          pulled = cache.acquire(image)
        rescue RuntimeImages::NotPullable, RuntimeImages::WorkerCache::Revoked => error
          acquisition_error = error
        ensure
          acquisition_finished << true
        end
      end
    ])

    expect(deleted_while_leased).to be(false)
    expect(acquisition_error).to be_present
    expect(pulled).to be_nil
  ensure
    cache&.release(pulled.entry) if pulled
  end
end
