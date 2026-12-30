require "rails_helper"
require "open3"
require "rbconfig"
require "timeout"
require "tmpdir"

RSpec.describe Ruby::StallDiagnostics do
  around do |example|
    Dir.mktmpdir("ruby-stall") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:hook) { described_class::HOOK_PATH }

  describe ".plan_for" do
    it "loads the hook through RUBYOPT for a Ruby workspace" do
      File.write(File.join(@dir, "Gemfile"), "")

      plan = described_class.plan_for(@dir)

      expect(plan).to be_a(Syrus::Host::EcosystemStallDiagnosticsPlan)
      expect(plan.env_append).to eq("RUBYOPT" => "-r#{hook}")
    end

    it "declines a workspace without a Gemfile, and no workspace at all" do
      expect(described_class.plan_for(@dir)).to be_nil
      expect(described_class.plan_for(nil)).to be_nil
    end
  end

  describe "the hook", :ci_only do
    def wait_for(path)
      Timeout.timeout(60, Timeout::Error, "Stall diagnostics child did not create #{path}") do
        sleep 0.05 until File.exist?(path)
      end
    end

    it "registers the process and answers SIGURG with every thread's backtrace" do
      script = <<~RUBY
        def spin_forever
          File.write(File.join(ENV.fetch("SYRUS_STALL_DIAGNOSTICS_DIR"), "threads-ready"), "")
          sleep
        end
        helper = Thread.new { Thread.current.name = "helper"; sleep }
        Thread.pass until helper.name == "helper" && helper.status == "sleep"
        spin_forever
      RUBY
      pid = Process.spawn({ "SYRUS_STALL_DIAGNOSTICS_DIR" => @dir, "RUBYOPT" => "-r#{hook}" }, RbConfig.ruby, "-e", script)
      begin
        wait_for(File.join(@dir, "threads-ready"))
        wait_for(File.join(@dir, "#{pid}.ready"))
        expect(File.read(File.join(@dir, "#{pid}.ready"))).to eq("URG")

        Process.kill("URG", pid)
        wait_for(File.join(@dir, "#{pid}.dump"))
        dump = File.read(File.join(@dir, "#{pid}.dump"))

        expect(dump).to start_with("pid #{pid} ")
        expect(dump).to include("spin_forever")
        expect(dump).to match(/thread helper \d+ sleep/)
        expect(Process.waitpid(pid, Process::WNOHANG)).to be_nil
      ensure
        Process.kill("KILL", pid)
        Process.wait(pid)
      end
    end

    it "stays inert without a diagnostics directory" do
      output, status = Open3.capture2e({ "RUBYOPT" => "-r#{hook}", "SYRUS_STALL_DIAGNOSTICS_DIR" => nil }, RbConfig.ruby, "-e",
        'print Signal.trap("URG", "DEFAULT").inspect')

      expect(status).to be_success
      expect(output).to eq("nil").or eq('"DEFAULT"').or eq('"SYSTEM_DEFAULT"')
    end

    it "leaves a signal the program already handles alone" do
      script = <<~RUBY
        require "io/wait"
        reader, writer = IO.pipe
        Signal.trap("URG") { writer.puts "program's own handler" }
        require #{hook.inspect}
        Process.kill("URG", Process.pid)
        abort "Program did not receive SIGURG" unless reader.wait_readable(60)
        puts reader.gets
      RUBY
      output, status = Open3.capture2e({ "SYRUS_STALL_DIAGNOSTICS_DIR" => @dir, "RUBYOPT" => nil }, RbConfig.ruby, "-e", script)

      expect(status).to be_success
      expect(output).to include("program's own handler")
      expect(Dir.children(@dir)).to be_empty
    end

    it "fails an RSpec example that outruns SYRUS_RSPEC_EXAMPLE_TIMEOUT_SECONDS, naming the line it was stuck on" do
      spec = File.join(@dir, "hang_spec.rb")
      File.write(spec, <<~RUBY)
        RSpec.describe "a hang" do
          it "spins" do
            sleep
          end

          it "passes" do
            expect(1).to eq(1)
          end
        end
      RUBY
      env = {
        "RUBYOPT" => "-r#{hook}",
        "SYRUS_RSPEC_EXAMPLE_TIMEOUT_SECONDS" => "1",
        "BUNDLE_GEMFILE" => Rails.root.join("Gemfile").to_s
      }
      output, status = Open3.capture2e(env, RbConfig.ruby, "-rbundler/setup", Gem.bin_path("rspec-core", "rspec"),
        "--order", "defined", spec, chdir: @dir)

      expect(status.exitstatus).to eq(1)
      expect(output).to match(%r{\[syrus\] example ran longer than 1s: \S*hang_spec\.rb:2 a hang spins})
      expect(output).to include("SyrusStallDump::ExampleTimeout")
      expect(output).to match(/hang_spec\.rb:3/)
      expect(output).to include("2 examples, 1 failure")
    end

    # ActiveSupport's connection monitor locks under
    # handle_interrupt(Exception => :never), so a thread waiting there never
    # receives the raise; the process must end rather than sit idle.
    it "ends the process when the stuck example defers every timeout raise" do
      spec = File.join(@dir, "deferred_spec.rb")
      File.write(spec, <<~RUBY)
        RSpec.describe "a deferred hang" do
          it "waits where interrupts are deferred" do
            Thread.handle_interrupt(Exception => :never) { sleep }
          end
        end
      RUBY
      env = {
        "RUBYOPT" => "-r#{hook}",
        "SYRUS_RSPEC_EXAMPLE_TIMEOUT_SECONDS" => "1",
        "BUNDLE_GEMFILE" => Rails.root.join("Gemfile").to_s
      }
      output, status = Open3.capture2e(env, RbConfig.ruby, "-rbundler/setup", Gem.bin_path("rspec-core", "rspec"),
        spec, chdir: @dir)

      expect(status.exitstatus).to eq(124)
      expect(output).to match(%r{\[syrus\] example ignored 3 timeouts after 1s; ending this process: \S*deferred_spec\.rb:2 a deferred hang})
      expect(output).to match(/deferred_spec\.rb:3/)
    end
  end
end
