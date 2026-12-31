require "rails_helper"

RSpec.describe WorkerHealthSampleAnalysis do
  def sample(**attrs)
    WorkerHostHealthSample.new({
      hostname: "worker-a",
      role: "worker",
      version: "abc123",
      observed_at: Time.zone.parse("2026-07-31T12:00:00Z")
    }.merge(attrs))
  end

  describe ".health_for" do
    it "starts CPU warnings at 90 percent utilization" do
      expect(described_class.health_for(sample(cpu_used_percent: 89.99))[:level]).to eq("ok")
      expect(described_class.health_for(sample(cpu_used_percent: 90))[:level]).to eq("warning")
    end

    %i[cpu io].each do |resource|
      it "starts corroborated #{resource} pressure warnings at 20 percent and critical alerts at 50 percent" do
        { 19.99 => "ok", 20 => "warning", 49.99 => "warning", 50 => "critical" }.each do |pressure, level|
          reading = sample("#{resource}_pressure_some": pressure, "#{resource}_pressure_full": pressure)
          expect(described_class.health_for(reading).fetch(:level)).to eq(level)
        end
      end
    end

    it "applies the shared worker pressure thresholds" do
      reading = sample(cpu_used_percent: 92.0, io_pressure_some: 55.0, io_pressure_full: 51.0)

      expect(described_class.health_for(reading)).to include(level: "critical", reasons: be_present)
      expect(described_class.dimensions_at_least(reading, "warning")).to contain_exactly(:cpu, :io_pressure)
      expect(described_class.critical_dimensions_for(reading)).to contain_exactly(:io_pressure)
    end

    # `some` counts time with at least one task stalled, which one large
    # sequential read or write drives high on an otherwise idle host -- a
    # grader cloning, building or running a suite. Escalating on it alone made
    # ordinary grader work look like a critical host and got that host's work
    # routed away from it.
    it "keeps high IO pressure some as warning when full pressure does not corroborate it" do
      reading = sample(cpu_used_percent: 1.0, memory_used_percent: 8.0, io_pressure_some: 86.09, io_pressure_full: 0.4)

      expect(described_class.health_for(reading)).to include(level: "warning", reasons: be_present)
      expect(described_class.dimensions_at_least(reading, "warning")).to contain_exactly(:io_pressure)
      expect(described_class.critical_dimensions_for(reading)).to be_empty
    end

    it "treats high IO pressure some as critical when full pressure corroborates it" do
      reading = sample(cpu_used_percent: 0.99, memory_used_percent: 7.83, io_pressure_some: 86.09, io_pressure_full: 86.03)

      expect(described_class.health_for(reading)).to include(level: "critical", reasons: be_present)
      expect(described_class.dimensions_at_least(reading, "warning")).to contain_exactly(:io_pressure)
      expect(described_class.critical_dimensions_for(reading)).to contain_exactly(:io_pressure)
    end

    it "keeps high CPU pressure some as warning when utilisation and full pressure are low" do
      reading = sample(
        cpu_used_percent: 6.1,
        load_1m: 1.8,
        cpu_pressure_some: 67.4,
        cpu_pressure_full: 0.0
      )

      expect(described_class.health_for(reading)).to include(level: "warning", reasons: be_present)
      expect(described_class.dimensions_at_least(reading, "warning")).to contain_exactly(:cpu_pressure)
      expect(described_class.critical_dimensions_for(reading)).to be_empty
    end

    it "treats high CPU pressure some as critical when full pressure corroborates it" do
      reading = sample(
        cpu_used_percent: 6.1,
        cpu_pressure_some: 67.4,
        cpu_pressure_full: 6.0
      )

      expect(described_class.health_for(reading)).to include(level: "critical", reasons: be_present)
      expect(described_class.dimensions_at_least(reading, "warning")).to contain_exactly(:cpu_pressure)
      expect(described_class.critical_dimensions_for(reading)).to contain_exactly(:cpu_pressure)
    end
  end

  describe ".critical_dimensions_for" do
    it "names the saturated dimensions by key rather than by reason prose" do
      sample = sample(
        cpu_used_percent: 99.0, io_pressure_some: 55.0, io_pressure_full: 51.0, memory_used_percent: 10.0
      )

      expect(described_class.critical_dimensions_for(sample)).to eq(%i[cpu io_pressure])
    end

    it "leaves out IO pressure that full pressure does not corroborate" do
      sample = sample(cpu_used_percent: 99.0, io_pressure_some: 55.0, io_pressure_full: 1.0)

      expect(described_class.critical_dimensions_for(sample)).to eq([ :cpu ])
    end

    it "leaves out dimensions that are only at warning" do
      sample = sample(io_pressure_some: 25.0, memory_used_percent: 90.0)

      expect(described_class.critical_dimensions_for(sample)).to be_empty
      expect(described_class.health_for(sample).fetch(:level)).to eq("warning")
    end

    it "reports corroborated CPU pressure as its own dimension" do
      sample = sample(cpu_pressure_some: 67.4, cpu_pressure_full: 6.0)

      expect(described_class.critical_dimensions_for(sample)).to eq([ :cpu_pressure ])
    end
  end

  describe ".summarize" do
    it "summarizes the wide sample fields consistently" do
      samples = [
        sample(observed_at: Time.zone.parse("2026-07-31T12:00:00Z"), load_1m: 1.0, load_5m: 1.5, load_15m: 2.0, cpu_pressure_full: 0.2, io_pressure_full: 0.4),
        sample(observed_at: Time.zone.parse("2026-07-31T12:01:00Z"), load_1m: 2.0, load_5m: 2.5, load_15m: 3.0, cpu_pressure_full: 0.6, io_pressure_full: 0.8)
      ]

      summary = described_class.summarize(samples)

      expect(summary).to include(
        sample_count: 2,
        first_observed_at: "2026-07-31T12:00:00Z",
        last_observed_at: "2026-07-31T12:01:00Z",
        load_1m: { avg: 1.5, max: 2.0 },
        load_5m: { avg: 2.0, max: 2.5 },
        load_15m: { avg: 2.5, max: 3.0 },
        cpu_pressure_full: { avg: 0.4, max: 0.6 },
        io_pressure_full: { avg: 0.6, max: 0.8 }
      )
    end
  end
end
