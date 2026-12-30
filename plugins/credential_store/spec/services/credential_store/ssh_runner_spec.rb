require "rails_helper"
require "rbconfig"

RSpec.describe CredentialStore::SshRunner do
  describe ".capture_mounts" do
    it "declares a writable capture workdir outside the application root" do
      mounts = described_class.capture_mounts

      expect(mounts.workdir).not_to eq(Pathname.new(Dir.pwd).expand_path.to_s)
      expect(mounts.workdir).not_to eq(Rails.root.to_s)
      expect(mounts).to be_writable(mounts.workdir)
      expect(mounts.read_write.map(&:host_path)).to contain_exactly(mounts.workdir)
      expect(File.writable?(mounts.workdir)).to be(true)
    end

    it "does not reproduce the read-only application-root capture failure" do
      result = described_class.call(env: {}, argv: [ RbConfig.ruby, "-e", "puts Dir.pwd" ])

      expect(result).to be_success
      workdir = Pathname.new(result.stdout.strip).realpath
      expect(workdir).not_to eq(Rails.root.realpath)
      expect(workdir).to be_writable
    end
  end

  it "preserves separate output streams and records the brokered command" do
    result = described_class.call(
      env: {},
      argv: [ RbConfig.ruby, "-e", '$stdout.write("remote out"); $stderr.write("remote err")' ]
    )

    expect(result).to be_success
    expect(result.stdout).to eq("remote out")
    expect(result.stderr).to eq("remote err")
    expect(result.status).to eq(0)
    expect(SpawnedProcess.order(:id).last).to have_attributes(
      kind: "chat_shell_command", outcome: "succeeded", exit_status: 0
    )
  end

  it "bounds TERM-resistant process groups and pipe-reader cleanup" do
    script = <<~'RUBY'
      trap("TERM") { STDOUT.syswrite("term #{Process.clock_gettime(Process::CLOCK_MONOTONIC)}\n") }
      reader, writer = IO.pipe
      fork do
        writer.close
        STDOUT.syswrite("child ready\n")
        reader.read
      end
      Process.wait
    RUBY
    result = Timeout.timeout(60, Timeout::Error, "SSH process group or pipe readers did not exit") do
      described_class.call(env: {}, argv: [ RbConfig.ruby, "-e", script ], timeout: 1)
    end
    expect(result.stdout).to include("child ready")
    # Measure cleanup from TERM, excluding interpreter startup and the requested
    # command timeout. Two seconds leaves ample headroom over the 250ms grace.
    term = result.stdout.lines.find { |line| line.start_with?("term ") }
    expect(term).to be_present
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - Float(term.split.last)).to be < 2
    expect(result.status).to eq(124)
    expect(SpawnedProcess.order(:id).last.outcome).to eq("timed_out")
  end
end
