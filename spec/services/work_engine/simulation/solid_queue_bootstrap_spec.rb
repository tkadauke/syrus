require "rails_helper"

RSpec.describe WorkEngine::Simulation::SolidQueueBootstrap do
  describe ".ensure!" do
    it "does not reset model metadata when the queue schema already exists" do
      described_class.ensure!
      pause = SolidQueue::Pause.create!(queue_name: "bootstrap-test")
      metadata = described_class::MODELS.index_with(&:columns_hash)

      described_class.ensure!

      expect(SolidQueue::Pause.where(id: pause.id)).to exist
      metadata.each do |model, columns|
        expect(model.columns_hash).to equal(columns), "Unexpected metadata reset for #{model}"
      end
    end

    it "resets model metadata after loading a missing queue schema" do
      ensure_solid_queue_test_tables!
      metadata = described_class::MODELS.index_with(&:columns_hash)
      drop_solid_queue_test_tables!

      described_class.ensure!

      expect(described_class.all_tables_exist?).to be(true)
      metadata.each do |model, columns|
        expect(model.columns_hash).not_to equal(columns), "Stale metadata for #{model} after bootstrap"
        expect(model.column_names).to match_array(model.connection.columns(model.table_name).map(&:name))
      end
    end
  end
end
