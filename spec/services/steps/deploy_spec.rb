require "rails_helper"
require "tmpdir"

RSpec.describe Steps::Deploy do
  let_it_be(:job)      { Factories.job }
  let(:workflow) { Workflows::Deploy.instantiate(job: job) }
  let(:step)     { workflow.steps.find_by!(kind: "deploy") }
  let(:run)      { step.runs.first || step.runs.create!(job: job, trigger_kind: workflow.trigger_kind) }
  let(:handler)  { described_class.new(run) }

  around do |ex|
    Dir.mktmpdir("syrus-deploy") do |dir|
      @ws_path = Pathname.new(dir)
      ex.run
    end
  end

  before do
    fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path)
    allow(handler).to receive(:workspace).and_return(fake_ws)
  end

  it "runs the configured deploy.run command" do
    File.write(@ws_path.join(".syrus.yml"), <<~YAML)
      deploy:
        run: echo deploying now
    YAML

    handler.call

    chunks = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(chunks).to include("$ echo deploying now")
    expect(chunks).to include("deploying now")
    expect(chunks).to include("deploy command completed successfully")
    expect(step.reload.details.to_h["deploy_failure"]).to be_nil
    expect(workflow.reload.artifact("deploy_failure")).to be_nil
  end

  it "raises StepFailed and records deploy_failure when the command fails" do
    File.write(@ws_path.join(".syrus.yml"), <<~YAML)
      deploy:
        run: exit 3
    YAML

    expect { handler.call }.to raise_error(Steps::Base::StepFailed)

    failure = step.reload.details["deploy_failure"]
    expect(failure).to include("command" => "exit 3", "exit_status" => 3)
    expect(workflow.reload.artifact("deploy_failure")).to include("command" => "exit 3")
  end

  it "passes the default 15 minute timeout to the process runner" do
    File.write(@ws_path.join(".syrus.yml"), "deploy:\n  run: echo hi\n")
    timeouts = []
    allow(ProcessRunner).to receive(:new).and_wrap_original do |orig, **kw|
      timeouts << kw[:timeout] if kw[:kind] == "deploy"
      orig.call(**kw)
    end

    handler.call

    expect(timeouts).to eq([ 900 ])
  end

  it "uses deploy.timeout_minutes and records timed_out with the configured limit" do
    File.write(@ws_path.join(".syrus.yml"), "deploy:\n  run: sleep 5\n  timeout_minutes: 7\n")
    result = ProcessRunner::Result.new(exit_status: nil, timed_out: true, stopped: false, silent_timed_out: false,
      operator_killed: false, aliveness_failed: false, duration_s: 420.0, spawned_process_id: nil)
    runner = instance_double(ProcessRunner, run: result)
    timeouts = []
    allow(ProcessRunner).to receive(:new).and_wrap_original do |orig, **kw|
      next orig.call(**kw) unless kw[:kind] == "deploy"

      timeouts << kw[:timeout]
      runner
    end

    expect { handler.call }.to raise_error(Steps::Base::StepFailed)

    expect(timeouts).to eq([ 420 ])
    failure = step.reload.details["deploy_failure"]
    expect(failure).to include("timed_out" => true, "timeout_s" => 420)
    expect(workflow.reload.artifact("deploy_failure")).to include("timeout_s" => 420)
  end

  it "raises StepFailed when .syrus.yml has no deploy: block configured" do
    File.write(@ws_path.join(".syrus.yml"), "grade: []\n")

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /no deploy\.run command configured/)
  end

  it "raises StepFailed when .syrus.yml is missing entirely" do
    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /no \.syrus\.yml found/)
  end

  it "raises StepFailed when .syrus.yml fails to parse" do
    File.write(@ws_path.join(".syrus.yml"), "deploy: [not, a, mapping]\n")

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.cause).to be_a(SyrusYml::ParseError)
    }
  end

  it "fails the step when deploy.credentials is configured but no plugin provides credential leases" do
    File.write(@ws_path.join(".syrus.yml"), <<~YAML)
      deploy:
        run: echo hi
        credentials:
          - credential: asc-token
            type: credential_store.generic
            env: ASC_TOKEN
    YAML
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:step_environment).and_return([])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /no enabled plugin provides credential leases/)
  end

  describe "a typed deploy plan" do
    let(:credentials) { {} }
    let(:outputs) { { "release_url" => "build/out/url.txt" } }
    let(:timeout_minutes) { 45 }
    let(:script) { "mkdir -p build/out\necho \"token=${MY_TOKEN:-none} key=${MY_KEY_FILE:-none} prev=${SYRUS_DEPLOY_PREVIOUS_OUTPUT_RELEASE_URL:-none}\"\necho https://apps.example.com/r/1 > build/out/url.txt\n" }
    let(:plan) do
      Syrus::Host::EcosystemDeployPlan.new(
        commands: [ Syrus::Host::EcosystemDeployCommand.new(name: "go", run: script) ],
        capabilities: { "os" => "macos" }, timeout_minutes: timeout_minutes, credentials: credentials,
        env: { "STATIC_FLAG" => "on", "EMPTY_ONE" => "" }, outputs: outputs, label: "Test"
      )
    end
    let(:config) do
      SyrusYml::DeployConfig.new(mode: "manual", run: plan.script, allow_unapproved: false, min_interval_minutes: nil, timeout_minutes: 15,
        type: "test_type", plan: plan)
    end
    let(:logs) { run.reload.job_logs.pluck(:chunk).join("\n") }

    def deploy_timeout_seen
      seen = nil
      allow(ProcessRunner).to receive(:new).and_wrap_original do |original, **kwargs|
        seen = kwargs[:timeout] if kwargs[:kind] == "deploy"
        original.call(**kwargs)
      end
      yield
      seen
    end

    before do
      File.write(@ws_path.join(".syrus.yml"), "deploy:\n  run: 'true'\n")
      allow(SyrusYml).to receive(:load_repo).and_call_original
      allow(SyrusYml).to receive(:load_repo).with(@ws_path).and_wrap_original do |load, path|
        load.call(path).with(deploy: config)
      end
    end

    it "uses the plan's timeout instead of the fixed default" do
      expect(deploy_timeout_seen { handler.call }).to eq(45.minutes.to_i)
    end

    it "keeps the fixed timeout for an untyped deploy" do
      allow(SyrusYml).to receive(:load_repo).with(@ws_path).and_call_original
      expect(deploy_timeout_seen { handler.call }).to eq(15.minutes.to_i)
    end

    it "collects declared outputs as the deploy_outputs artifact and logs them" do
      handler.call

      expect(workflow.reload.artifact("deploy_outputs")).to eq("release_url" => "https://apps.example.com/r/1")
      expect(logs).to include("output release_url: https://apps.example.com/r/1")
    end

    context "when a declared output was not produced" do
      let(:outputs) { { "release_url" => "build/out/missing.txt", "escape" => "../outside.txt" } }

      it "logs it and does not fail the deploy" do
        handler.call

        expect(workflow.reload.artifact("deploy_outputs")).to be_nil
        expect(logs).to include("was not produced")
      end
    end

    context "when a declared output is a symlink to a file outside the workspace" do
      let(:outputs) { { "release_url" => "build/out/url.txt" } }
      let(:script) { "true" }

      it "refuses to read it" do
        outside = Pathname.new(Dir.mktmpdir("syrus-outside")).join("secret.txt")
        File.write(outside, "top-secret-value")
        FileUtils.mkdir_p(@ws_path.join("build/out"))
        File.symlink(outside, @ws_path.join("build/out/url.txt"))

        handler.call

        expect(workflow.reload.artifact("deploy_outputs")).to be_nil
        expect(logs).not_to include("top-secret-value")
        expect(logs).to include("was not produced")
      ensure
        FileUtils.rm_rf(outside.dirname) if outside
      end
    end

    it "exposes the previous successful deploy's sha and outputs to the script" do
      previous = Workflows::Deploy.instantiate(job: Factories.job(repository: job.repository))
      previous.set_artifact!("deploy_sha", "abc123")
      previous.set_artifact!("deploy_outputs", { "release_url" => "https://old.example.com" })
      previous.update_columns(state: "succeeded", finished_at: Time.current)

      handler.call

      expect(logs).to include("prev=https://old.example.com")
    end

    it "passes plan env, dropping empty values" do
      env_seen = nil
      allow(ProcessRunner).to receive(:new).and_wrap_original do |original, **kwargs|
        env_seen = kwargs[:env] if kwargs[:kind] == "deploy"
        original.call(**kwargs)
      end

      handler.call

      expect(env_seen).to include("STATIC_FLAG" => "on", "SYRUS_DEPLOY_BRANCH" => job.repository.default_branch)
      expect(env_seen).not_to have_key("EMPTY_ONE")
      expect(env_seen["SYRUS_DEPLOY_CI_URL"]).to include("?tab=workflows#workflow-#{workflow.id}")
    end

    context "with credential handles" do
      let(:credentials) do
        { "MY_TOKEN" => { "handle" => "tok", "delivery" => "env" }, "MY_KEY_FILE" => { "handle" => "key", "delivery" => "file" } }
      end
      let(:secrets) { { "tok" => "s3cr3t-token-value", "key" => "-----BEGIN KEY-----\nabc\n" } }

      before do
        allow(Syrus::Plugin::Dispatch).to receive(:call).and_call_original
        allow(Syrus::Plugin::Dispatch).to receive(:call).with(:ecosystem, :deploy_credential, anything) { |*, ctx| secrets[ctx.handle] }
      end

      it "injects env secrets and file paths, scrubs the output, and removes the files afterwards" do
        file_content = nil
        allow(ProcessRunner).to receive(:new).and_wrap_original do |original, **kwargs|
          next original.call(**kwargs) unless kwargs[:kind] == "deploy"

          file_content = File.read(kwargs[:env]["MY_KEY_FILE"])
          expect(File.stat(kwargs[:env]["MY_KEY_FILE"]).mode & 0o777).to eq(0o600)
          original.call(**kwargs)
        end

        handler.call

        expect(file_content).to eq(secrets["key"])
        expect(logs).to include("token=")
        expect(logs).not_to include("s3cr3t-token-value")
        expect(Dir.glob(@ws_path.join(".syrus/deploy-credentials/*"))).to be_empty
      end

      context "when a plan secret has surrounding whitespace" do
        let(:secrets) { { "tok" => "s3cr3t-token-value\n", "key" => " key-material " } }
        let(:script) { "printf '%s\\n' \"${MY_TOKEN%$'\\n'}\"; cat \"$MY_KEY_FILE\"" }
        let(:outputs) { {} }

        it "redacts both raw and whitespace-stripped forms" do
          handler.call

          expect(logs).not_to include("s3cr3t-token-value")
          expect(logs).not_to include("key-material")
        end
      end

      context "when a declared output contains plan credentials" do
        let(:script) do
          "mkdir -p build/out; printf 'url=https://example.test/%s key=%s' \"${MY_TOKEN%$'\\n'}\" \"$(cat \"$MY_KEY_FILE\")\" > build/out/url.txt"
        end
        let(:secrets) { { "tok" => "s3cr3t-token-value\n", "key" => "key-material" } }

        it "redacts the artifact and log before the values can be reused" do
          handler.call

          output = workflow.reload.artifact("deploy_outputs").fetch("release_url")
          expect(output).to eq("url=https://example.test/ key=")
          expect(logs).not_to include("s3cr3t-token-value")
          expect(logs).not_to include("key-material")
        end
      end

      context "when the output echoes a secret split across chunks, and a short secret" do
        let(:secrets) { { "tok" => "s3cr3t-token-value", "key" => "ab" } }
        let(:script) { "true" }

        it "redacts across chunk boundaries and redacts short values" do
          allow(ProcessRunner).to receive(:new).and_wrap_original do |original, **kwargs|
            next original.call(**kwargs) unless kwargs[:kind] == "deploy"

            callback = kwargs[:on_output_chunk]
            kwargs[:on_output_chunk] = ->(chunk) {
              callback.call("x s3cr3t-tok")
              callback.call("en-value y ab z\n")
            }
            original.call(**kwargs)
          end

          handler.call

          expect(logs).not_to include("s3cr3t")
          expect(logs).not_to include("en-value")
          expect(logs).not_to match(/\bab\b/)
        end
      end

      context "when the plan names the URL a secret is sent to" do
        let(:credentials) { { "MY_TOKEN" => { "handle" => "tok", "delivery" => "env", "url" => "https://apps.example.com/api/apps/upload" } } }

        it "passes that URL to the credential provider" do
          handler.call

          expect(Syrus::Plugin::Dispatch).to have_received(:call).with(
            :ecosystem, :deploy_credential,
            having_attributes(handle: "tok", url: "https://apps.example.com/api/apps/upload")
          )
        end
      end

      it "fails the step, naming the variable, when no provider resolves a handle" do
        secrets.delete("tok")

        expect { handler.call }.to raise_error(Steps::Base::StepFailed, /deploy credential MY_TOKEN: no enabled credential provider resolved "tok"/)
      end

      it "surfaces a provider's validation error as a step failure" do
        allow(Syrus::Plugin::Dispatch).to receive(:call).with(:ecosystem, :deploy_credential, anything)
          .and_raise(Syrus::Plugin::Dispatch::ValidationError.new("credential revoked"))

        expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
          expect(error.cause).to be_a(Syrus::Plugin::Dispatch::ValidationError)
        }
      end
    end
  end
end

RSpec.describe Steps::Deploy::StreamRedactor do
  it "redacts a secret split across feeds and flushes held text on finish" do
    redactor = described_class.new([ "hunter2" ])
    out = redactor.feed("pw=hun") + redactor.feed("ter2 and hun") + redactor.finish

    expect(out).to eq("pw= and hun")
  end

  it "redacts one-character secrets" do
    redactor = described_class.new([ "z" ])

    expect(redactor.feed("abz") + redactor.finish).to eq("ab")
  end

  it "deletes secrets that collide with the former replacement marker" do
    [ "credential", "redacted", "[credential redacted]" ].each do |secret|
      redactor = described_class.new([ secret ])
      output = redactor.feed("before #{secret} after") + redactor.finish

      expect(output).not_to include(secret)
      expect(output).to eq("before  after")
    end
  end

  it "redacts again when deletion joins surrounding text into a new secret" do
    redactor = described_class.new([ "ab" ])

    expect(redactor.feed("aabb") + redactor.finish).to eq("")
  end

  it "redacts overlapping secrets under every chunking" do
    secrets = [ "abc", "ab", "bc" ]
    text = "xabcy"
    chunkings = (0...(1 << (text.length - 1))).map do |cuts|
      start = 0
      (0...(text.length - 1)).filter_map do |index|
        next unless cuts[index] == 1

        text[start..index].tap { start = index + 1 }
      end + [ text[start..] ]
    end

    chunkings.each do |chunks|
      redactor = described_class.new(secrets)
      output = chunks.map { |chunk| redactor.feed(chunk) }.join + redactor.finish
      secrets.each { |secret| expect(output).not_to include(secret) }
    end
  end
end
