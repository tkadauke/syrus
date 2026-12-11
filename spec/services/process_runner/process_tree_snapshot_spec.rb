require "rails_helper"
require "tmpdir"

RSpec.describe ProcessRunner::ProcessTreeSnapshot do
  around do |example|
    Dir.mktmpdir("proc-root") do |root|
      @root = root
      FileUtils.mkdir_p(File.join(root, "self"))
      example.run
    end
  end

  def fake_process(pid, ppid:, comm:, state: "S", cmdline: comm, wchan: "futex_wait_queue", fds: {})
    dir = File.join(@root, pid.to_s)
    FileUtils.mkdir_p(File.join(dir, "task", pid.to_s))
    FileUtils.mkdir_p(File.join(dir, "fd"))
    # Fields after the command name: state ppid pgrp session tty tpgid flags
    # minflt cminflt majflt cmajflt utime stime ...
    File.write(File.join(dir, "stat"), "#{pid} (#{comm}) #{state} #{ppid} #{pid} #{pid} 0 -1 0 0 0 0 0 150 50 0 0\n")
    File.write(File.join(dir, "status"), "Name:\t#{comm}\nvoluntary_ctxt_switches:\t10\nnonvoluntary_ctxt_switches:\t2\n")
    File.write(File.join(dir, "wchan"), wchan)
    File.write(File.join(dir, "cmdline"), cmdline.split.join("\0"))
    fds.each { |fd, target| File.symlink(target, File.join(dir, "fd", fd.to_s)) }
  end

  it "describes the root and its descendants only, nested by parentage" do
    fake_process(100, ppid: 1, comm: "bash", cmdline: "bash -c bin/rspec-ci")
    fake_process(101, ppid: 100, comm: "ruby", cmdline: "ruby bin/rspec spec/a_spec.rb", state: "R",
      fds: { 0 => "/dev/null", 1 => "pipe:[42]" })
    fake_process(102, ppid: 101, comm: "rspec (worker)", cmdline: "ruby bin/rspec spec/b_spec.rb")
    fake_process(200, ppid: 1, comm: "unrelated")

    text = described_class.capture(100, sample_seconds: 0.01, proc_root: @root)

    expect(text).to include("process tree under 100")
    expect(text).to match(/^  pid 100 sleeping .*bash -c bin\/rspec-ci$/)
    expect(text).to match(/^    pid 101 running cpu=0% wakeups=0\/s wchan=futex_wait_queue threads=1 ruby bin\/rspec spec\/a_spec.rb$/)
    expect(text).to include("      fds: 0->/dev/null, 1->pipe:[42]")
    expect(text).to match(/^      pid 102 /)
    expect(text).not_to include("unrelated")
  end

  it "reads a command name that contains spaces and parentheses" do
    fake_process(100, ppid: 1, comm: "a (b) c", cmdline: "")

    expect(described_class.capture(100, sample_seconds: 0.01, proc_root: @root)).to include("pid 100 sleeping").and include("a (b) c")
  end

  it "says so when the root has already exited" do
    expect(described_class.capture(100, sample_seconds: 0.01, proc_root: @root)).to eq("process 100 has exited\n")
  end
end
