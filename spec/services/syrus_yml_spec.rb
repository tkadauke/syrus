require "rails_helper"
require "tmpdir"

RSpec.describe SyrusYml do
  around do |ex|
    Dir.mktmpdir("syrus-yml") { |dir| @dir = dir; ex.run }
  end

  def parse(contents)
    described_class.new(contents).parse
  end

  def write_config(contents)
    File.write(File.join(@dir, ".syrus.yml"), contents)
  end

  it "parses security review configuration" do
    config = parse(<<~YAML)
      security_review:
        rounds: 3
        required: true
        criteria:
          - Verify tenant authorization.
    YAML

    expect(config.security_review).to eq(described_class::SecurityReviewConfig.new(
      rounds: 3, required: true, criteria: [ "Verify tenant authorization." ]
    ))
  end

  it "clamps security review rounds" do
    expect(Rails.logger).to receive(:warn).with(/security_review\.rounds 11 outside 0\.\.10; clamping/)
    expect(parse("security_review:\n  rounds: 11\n").security_review.rounds).to eq(10)
  end

  it "wraps disallowed YAML classes as parse errors" do
    expect { parse("preview:\n  env:\n    RELEASE: 2024-01-01\n") }
      .to raise_error(described_class::ParseError, /YAML parse error.*Date/)
  end

  it "rejects oversized configuration before parsing" do
    stub_const("#{described_class}::MAX_CONFIG_BYTES", 10)

    expect { parse("prepare: false\n") }
      .to raise_error(described_class::ParseError, /maximum size of 10 bytes/)
  end

  it "parses merge train failure policy rungs" do
    config = parse(<<~YAML)
      merge_train:
        failure_policy:
          - keep_assembly
          - keep_fixes
          - restart
    YAML

    expect(config.merge_train.failure_policy).to eq([ "keep_assembly", "keep_fixes", "restart" ])
  end

  it "rejects malformed merge train configuration" do
    expect {
      parse("merge_train:\n  failure_policy: keep_assembly\n")
    }.to raise_error(SyrusYml::ParseError, /merge_train\.failure_policy/)
  end

  it "parses the full grade form" do
    config = parse(<<~YAML)
      grade:
        max_iterations: 5
        steps:
          - name: tests
            run: bin/rspec
            required: true
          - name: lint
            run: bin/rubocop
            timeout_minutes: 5
    YAML

    expect(config.grade.max_iterations).to eq(5)
    expect(config.grade.failures).to eq("strict")
    expect(config.grade.steps).to eq([
      described_class::GradeStep.new(name: "tests", run: "bin/rspec", ci: nil, phases: %w[review landing ci], description: nil, required: true, timeout_minutes: 15, when_files_changed: nil, junit_output: nil, failures: "strict", base_retry: nil, deps: []),
      described_class::GradeStep.new(name: "lint", run: "bin/rubocop", ci: nil, phases: %w[review landing ci], description: nil, required: true, timeout_minutes: 5, when_files_changed: nil, junit_output: nil, failures: "strict", base_retry: nil, deps: [])
    ])
  end

  it "keeps a grader required when required has no value" do
    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
          required:
    YAML

    expect(config.grade.steps.first.required).to eq(true)
  end

  it "parses the bare grade array form using AppSetting.grade_max_iterations" do
    AppSetting.current.update!(grade_max_iterations: 7)

    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
    YAML

    expect(config.grade.max_iterations).to eq(7)
    expect(config.grade.failures).to eq("strict")
    expect(config.grade.steps).to eq([
      described_class::GradeStep.new(name: "tests", run: "bin/rspec", ci: nil, phases: %w[review landing ci], description: nil, required: true, timeout_minutes: 15, when_files_changed: nil, junit_output: nil, failures: "strict", base_retry: nil, deps: [])
    ])
  end

  it "treats graders with run as custom by default" do
    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/test
    YAML

    expect(config.grade.steps.first.name).to eq("tests")
    expect(config.grade.steps.first.run).to eq("bin/test")
  end

  it "requires an explicit boolean before a grader failure is technically overridable" do
    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/test
          technically_overridable: true
    YAML

    expect(config.grade.steps.first.metadata).to include("technically_overridable" => true)
    expect {
      parse("grade:\n  - name: tests\n    run: bin/test\n    technically_overridable: sometimes\n")
    }.to raise_error(described_class::ParseError, /technically_overridable: must be true or false/)
  end

  it "allows explicit custom grader type for shell commands" do
    config = parse(<<~YAML)
      grade:
        - type: custom
          name: tests
          run: bin/test
    YAML

    expect(config.grade.steps.first.name).to eq("tests")
    expect(config.grade.steps.first.run).to eq("bin/test")
  end

  it "expands plugin-defined grader types" do
    provider = Class.new do
      def self.grader_types(context)
        config = context.config
        default_failures = context.default_failures
        [
          SyrusYml::GradeStep.new(
            name: config["name"] || "example",
            run: "bin/example",
            ci: nil,
            phases: %w[review landing ci],
            description: nil,
            required: true,
            timeout_minutes: 15,
            when_files_changed: nil,
            junit_output: nil,
            failures: default_failures,
            base_retry: nil,
            deps: []
          )
        ]
      end
    end
    register_ecosystem_provider(name: "example-grader", provider:, implements: %i[grader_types], key: :example)

    config = parse(<<~YAML)
      grade:
        failures: allow_inherited
        steps:
          - type: example
            name: smoke
            technically_overridable: true
    YAML

    expect(config.grade.steps.first.name).to eq("smoke")
    expect(config.grade.steps.first.run).to eq("bin/example")
    expect(config.grade.steps.first.failures).to eq("allow_inherited")
    expect(config.grade.steps.first.metadata).to include("technically_overridable" => true)
  end

  it "rejects plugin-defined grader types with run commands" do
    expect {
      parse(<<~YAML)
        grade:
          - type: rspec
            run: bundle exec rspec
      YAML
    }.to raise_error(described_class::ParseError, /cannot be used with plugin grader type/)
  end

  it "rejects unknown plugin-defined grader types" do
    expect {
      parse(<<~YAML)
        grade:
          - type: missing
      YAML
    }.to raise_error(described_class::ParseError, /unknown grader type "missing"/)
  end

  it "defaults grade.rerun_only_failed to true in the full form" do
    config = parse(<<~YAML)
      grade:
        steps:
          - name: tests
            run: bin/rspec
    YAML

    expect(config.grade.rerun_only_failed).to eq(true)
  end

  it "defaults grade.rerun_only_failed to true in the bare array form" do
    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
    YAML

    expect(config.grade.rerun_only_failed).to eq(true)
  end

  it "parses grade.rerun_only_failed: true" do
    config = parse(<<~YAML)
      grade:
        rerun_only_failed: true
        steps:
          - name: tests
            run: bin/rspec
    YAML

    expect(config.grade.rerun_only_failed).to eq(true)
  end

  it "rejects a non-boolean grade.rerun_only_failed" do
    expect {
      parse(<<~YAML)
        grade:
          rerun_only_failed: yes-please
          steps:
            - name: tests
              run: bin/rspec
      YAML
    }.to raise_error(described_class::ParseError, /grade\.rerun_only_failed: must be a boolean/)
  end

  it "preserves prepare while parsing grade" do
    config = parse(<<~YAML)
      prepare:
        - bundle install
      grade:
        - name: tests
          run: bin/rspec
    YAML

    expect(config.prepare).to eq([ "bundle install" ])
    expect(config.grade.steps.first.name).to eq("tests")
  end

  it "parses credential-aware script declarations without secret material" do
    config = parse(<<~YAML)
      scripts:
        deploy:
          run: ./deploy.sh
          description: Deploy the appliance.
          allow_agent_invocation: true
          credentials:
            - name: ssh
              credential: homeassistant-ssh
              type: ssh_private_key
              wrapper: ssh-agent
              purpose: deploy
              tool: credential.ssh-agent
              target:
                host: ha.example.com
            - name: api
              credential: deploy-api
              type: credential_store.url_token
              wrapper: exec
              env: SERVICE_TOKEN
              purpose: deploy
              tool: credential.exec
              target:
                base_url: https://ha.example.com
    YAML

    script = config.scripts.fetch("deploy")
    expect(script).to eq(
      described_class::ScriptConfig.new(
        name: "deploy",
        command: "./deploy.sh",
        description: "Deploy the appliance.",
        allow_agent_invocation: true,
        credentials: [
          described_class::ScriptCredentialRequirement.new(
            name: "ssh",
            credential: "homeassistant-ssh",
            type: "ssh_private_key",
            wrapper: "ssh-agent",
            env: nil,
            purpose: "deploy",
            tool: "credential.ssh-agent",
            target: { "host" => "ha.example.com" }
          ),
          described_class::ScriptCredentialRequirement.new(
            name: "api",
            credential: "deploy-api",
            type: "credential_store.url_token",
            wrapper: "exec",
            env: "SERVICE_TOKEN",
            purpose: "deploy",
            tool: "credential.exec",
            target: { "base_url" => "https://ha.example.com" }
          )
        ]
      )
    )
  end

  it "rejects script credential declarations that look like secret material" do
    expect {
      parse(<<~YAML)
        scripts:
          deploy:
            run: ./deploy.sh
            credentials:
              - credential: supersecrettokenmaterialthatlookspasted1234567890
                type: token
      YAML
    }.to raise_error(described_class::ParseError, /must be a credential handle/)
  end

  it "allows safe script credential target values that contain auth in hostnames or URLs" do
    config = parse(<<~YAML)
      scripts:
        deploy:
          run: ./deploy.sh
          credentials:
            - credential: deploy-token
              type: credential_store.url_token
              target:
                host: auth.example.com
                base_url: https://auth.example.com
    YAML

    target = config.scripts.fetch("deploy").credentials.first.target
    expect(target).to eq(
      "host" => "auth.example.com",
      "base_url" => "https://auth.example.com"
    )
  end

  it "rejects script credential target keys that describe secret material" do
    expect {
      parse(<<~YAML)
        scripts:
          deploy:
            run: ./deploy.sh
            credentials:
              - credential: deploy-token
                type: credential_store.url_token
                target:
                  token: hidden
      YAML
    }.to raise_error(described_class::ParseError, /must not include secret-bearing keys/)
  end

  it "parses explicit builder target controls and artifact references" do
    config = parse(<<~YAML)
      targets:
        - name: assets
          kind: builder
          run: npm run build
          sources: ["app/frontend/**/*"]
          deps: [//:repo]
          timeout_minutes: 20
          cost: expensive
          hot: true
          critical: false
          downstream_dependents: 3
          artifacts: ["dist/**/*"]
    YAML

    target = config.targets.first
    expect(target.name).to eq("assets")
    expect(target.kind).to eq("builder")
    expect(target.command).to eq("npm run build")
    expect(target.sources).to eq([ "app/frontend/**/*" ])
    expect(target.deps).to eq([ "//:repo" ])
    expect(target.timeout_minutes).to eq(20)
    expect(target.metadata).to include(
      "cost" => "expensive",
      "hot" => true,
      "critical" => false,
      "downstream_dependents" => 3,
      "artifacts" => [ "dist/**/*" ]
    )
  end

  it "parses normalized project, target, and grader execution capabilities" do
    config = parse(<<~YAML)
      project:
        id: ios
        capabilities:
          os: macOS
      targets:
        - name: simulator-tests
          kind: grader
          run: xcodebuild test
          capabilities:
            os: [macos]
      grade:
        - name: backend
          run: bin/rspec
          capabilities:
            os: linux
    YAML

    expect(config.project.capabilities.to_h).to eq("os" => [ "macos" ])
    expect(config.targets.first.capabilities.to_h).to eq("os" => [ "macos" ])
    expect(config.grade.steps.first.capabilities.to_h).to eq("os" => [ "linux" ])
  end

  it "parses a grader resource request" do
    config = parse(<<~YAML)
      grade:
        - name: backend
          run: bin/rspec
          resources:
            cpu: all
            cpu_min: 2
            memory: 6GB
        - name: lint
          run: bin/rubocop
    YAML

    request = config.grade.steps.first.resources
    expect(request).to be_unbounded_cpu
    expect(request.cpu_min).to eq(2)
    expect(request.memory_bytes).to eq(6 * 1024**3)
    # An undeclared grader keeps a nil request; GraderResourceGrant reads that
    # as the serial default rather than a claim on the host.
    expect(config.grade.steps.last.resources).to be_nil
  end

  it "rejects a malformed grader resource request with the config path attached" do
    expect { parse(<<~YAML) }.to raise_error(SyrusYml::ParseError, /grade\.steps\[0\]\.resources.*unknown keys cpus/)
      grade:
        - name: backend
          run: bin/rspec
          resources:
            cpus: 4
    YAML
  end

  it "parses an iOS project with Xcode execution details carried by commands" do
    config = parse(<<~YAML)
      project:
        id: ios
        label: iOS App
        kind: ios_app
        capabilities:
          os: macos

      targets:
        - name: app-sources
          kind: application
          sources:
            - "App/**/*.swift"
            - "MobileApp.xcworkspace/**"

        - name: test
          kind: grader
          run: >
            xcodebuild test
            -workspace MobileApp.xcworkspace
            -scheme MobileApp
            -destination 'platform=iOS Simulator,name=iPhone 16,OS=latest'
            -derivedDataPath "$PWD/.syrus/DerivedData"
            -resultBundlePath "$PWD/build/syrus/MobileApp.xcresult"
            CODE_SIGNING_ALLOWED=NO
            CODE_SIGNING_REQUIRED=NO
          deps: [":app-sources"]
          phases: [review, landing, ci]
          timeout_minutes: 45
          capabilities:
            os: macos
    YAML

    expect(config.project.kind).to eq("ios_app")
    expect(config.project.capabilities.to_h).to eq("os" => [ "macos" ])
    expect(config.targets.second.command).to include("xcodebuild test")
    expect(config.targets.second.command).to include("-destination 'platform=iOS Simulator,name=iPhone 16,OS=latest'")
    expect(config.targets.second.deps).to eq([ ":app-sources" ])
    expect(config.targets.second.capabilities.to_h).to eq("os" => [ "macos" ])
  end

  it "rejects unsupported OS values with the owning field path" do
    expect {
      parse(<<~YAML)
        targets:
          - name: ios-tests
            kind: grader
            run: xcodebuild test
            capabilities:
              os: [windows]
      YAML
    }.to raise_error(described_class::ParseError, /targets\[0\]\.capabilities\.os: values must be one of linux, macos/)
  end

  it "rejects unknown capability dimensions" do
    expect {
      parse(<<~YAML)
        project:
          capabilities:
            gpu: metal
      YAML
    }.to raise_error(described_class::ParseError, /project\.capabilities.*forbidden keys: gpu.*Only os is permitted/)
  end

  it "rejects non-positive explicit target timeouts" do
    expect {
      parse(<<~YAML)
        targets:
          - name: assets
            kind: builder
            run: npm run build
            timeout_minutes: 0
      YAML
    }.to raise_error(described_class::ParseError, /targets\[0\]\.timeout_minutes: must be a positive integer/)
  end

  it "parses post-checkout hooks" do
    config = parse(<<~YAML)
      hooks:
        post_checkout:
          - bundle exec rails db:migrate
          - bin/yarn install --frozen-lockfile
    YAML

    expect(config.hooks.post_checkout).to eq([
      "bundle exec rails db:migrate",
      "bin/yarn install --frozen-lockfile"
    ])
  end

  it "parses adversarial review rounds" do
    config = parse(<<~YAML)
      adversarial_review:
        rounds: 2
    YAML

    expect(config.adversarial_review.rounds).to eq(2)
    expect(config.adversarial_review.required).to be(false)
  end

  it "parses adversarial review required policy" do
    config = parse(<<~YAML)
      adversarial_review:
        rounds: 2
        required: true
    YAML

    expect(config.adversarial_review.required).to be(true)
  end

  it "clamps adversarial review rounds above the hard ceiling with a warning" do
    expect(Rails.logger).to receive(:warn).with(/adversarial_review\.rounds 12 outside 0\.\.10; clamping/)

    config = parse(<<~YAML)
      adversarial_review:
        rounds: 12
    YAML

    expect(config.adversarial_review.rounds).to eq(10)
  end

  it "rejects missing adversarial review rounds" do
    expect {
      parse(<<~YAML)
        adversarial_review: {}
      YAML
    }.to raise_error(described_class::ParseError, /adversarial_review\.rounds: is required/)
  end

  it "rejects non-integer adversarial review rounds" do
    expect {
      parse(<<~YAML)
        adversarial_review:
          rounds: many
      YAML
    }.to raise_error(described_class::ParseError, /adversarial_review\.rounds: must be an integer/)
  end

  it "parses adversarial_review criteria when present" do
    config = parse(<<~YAML)
      adversarial_review:
        rounds: 1
        criteria:
          - Verify all new endpoints enforce authentication
          - Check that database queries use parameterized inputs
    YAML

    expect(config.adversarial_review.criteria).to eq([
      "Verify all new endpoints enforce authentication",
      "Check that database queries use parameterized inputs"
    ])
  end

  it "defaults adversarial_review criteria to [] when absent" do
    config = parse(<<~YAML)
      adversarial_review:
        rounds: 1
    YAML

    expect(config.adversarial_review.criteria).to eq([])
  end

  it "accepts an empty adversarial_review criteria array" do
    config = parse(<<~YAML)
      adversarial_review:
        rounds: 1
        criteria: []
    YAML

    expect(config.adversarial_review.criteria).to eq([])
  end

  it "rejects a non-array adversarial_review criteria value" do
    expect {
      parse(<<~YAML)
        adversarial_review:
          rounds: 1
          criteria: "enforce auth"
      YAML
    }.to raise_error(described_class::ParseError, /adversarial_review\.criteria: must be an array of strings/)
  end

  it "strips blank entries from adversarial_review criteria" do
    config = parse(<<~YAML)
      adversarial_review:
        rounds: 1
        criteria:
          - Enforce authentication
          - "   "
          - ""
          - Check parameterized queries
    YAML

    expect(config.adversarial_review.criteria).to eq([
      "Enforce authentication",
      "Check parameterized queries"
    ])
  end

  it "parses review_notes criteria and low_signal guidance" do
    config = parse(<<~YAML)
      review_notes:
        criteria:
          - Surface shared services and lifecycle changes
        low_signal:
          - Avoid ordinary test bodies
    YAML

    expect(config.review_notes.criteria).to eq([ "Surface shared services and lifecycle changes" ])
    expect(config.review_notes.low_signal).to eq([ "Avoid ordinary test bodies" ])
  end

  it "defaults review_notes arrays to [] when absent" do
    config = parse(<<~YAML)
      review_notes: {}
    YAML

    expect(config.review_notes.criteria).to eq([])
    expect(config.review_notes.low_signal).to eq([])
  end

  it "rejects non-array review_notes values" do
    expect {
      parse(<<~YAML)
        review_notes:
          criteria: Surface services
      YAML
    }.to raise_error(described_class::ParseError, /review_notes\.criteria: must be an array of strings/)

    expect {
      parse(<<~YAML)
        review_notes:
          low_signal: Routine tests
      YAML
    }.to raise_error(described_class::ParseError, /review_notes\.low_signal: must be an array of strings/)
  end

  it "rejects non-string review_notes entries" do
    expect {
      parse(<<~YAML)
        review_notes:
          criteria:
            - 123
      YAML
    }.to raise_error(described_class::ParseError, /review_notes\.criteria\[0\]: must be a string/)
  end

  it "strips blank entries from review_notes arrays" do
    config = parse(<<~YAML)
      review_notes:
        criteria:
          - "  Shared services  "
          - ""
        low_signal:
          - "   "
          - Fixture churn
    YAML

    expect(config.review_notes.criteria).to eq([ "Shared services" ])
    expect(config.review_notes.low_signal).to eq([ "Fixture churn" ])
  end

  it "rejects non-mapping hooks" do
    expect {
      parse(<<~YAML)
        hooks:
          - bundle exec rails db:migrate
      YAML
    }.to raise_error(described_class::ParseError, /hooks: must be a mapping/)
  end

  it "rejects non-array post-checkout hooks" do
    expect {
      parse(<<~YAML)
        hooks:
          post_checkout: bundle exec rails db:migrate
      YAML
    }.to raise_error(described_class::ParseError, /hooks\.post_checkout: must be an array of commands/)
  end

  it "loads .syrus.yml from a repository path" do
    write_config(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
    YAML

    expect(described_class.load_repo(@dir).grade.steps.first.run).to eq("bin/rspec")
  end

  it "enables the security review for this repository" do
    security_review = described_class.load_repo(Rails.root).security_review

    expect(security_review.rounds).to eq(5)
    expect(security_review.required).to be(false)
    expect(security_review.criteria).not_to be_empty
  end

  it "defaults required to true and coerces advisory steps through Rails boolean semantics" do
    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
          required: false
        - name: lint
          run: bin/rubocop
          required: "false"
    YAML

    expect(config.grade.steps.first.required).to be(false)
    expect(config.grade.steps.second.required).to be(false)
  end

  it "parses when_files_changed as an array of glob patterns" do
    config = parse(<<~YAML)
      grade:
        - name: website-build
          run: npm --prefix website run build
          when_files_changed:
            - "website/**"
            - "docs/**"
        - name: rspec
          run: bin/rspec
    YAML

    expect(config.grade.steps.first.when_files_changed).to eq(%w[website/** docs/**])
    expect(config.grade.steps.second.when_files_changed).to be_nil
  end

  it "parses an optional CI grader command" do
    config = parse(<<~YAML)
      grade:
        - name: rspec
          run: bin/rspec
          ci: RUN_CI_ONLY_SPECS=true bin/rspec
    YAML

    expect(config.grade.steps.first.run).to eq("bin/rspec")
    expect(config.grade.steps.first.ci).to eq("RUN_CI_ONLY_SPECS=true bin/rspec")
  end

  it "parses grader phases" do
    config = parse(<<~YAML)
      grade:
        - name: smoke
          run: bin/smoke
          phases: review
        - name: rspec
          run: bin/rspec
          phases: [landing, ci]
    YAML

    expect(config.grade.steps.first.phases).to eq(%w[review])
    expect(config.grade.steps.second.phases).to eq(%w[landing ci])
  end

  # A fail_fast grader's genuine failure stops the rest of its round
  # (GraderFailFast); each grade step records the phases it does that in.
  describe "fail_fast" do
    def fail_fast_phases(step) = step.metadata[GraderFailFast::PHASES_KEY]

    def grader_with(fail_fast)
      parse(<<~YAML).grade.steps.sole
        grade:
          - name: consistency
            run: bin/consistency
            phases: [review, landing]
            fail_fast: #{fail_fast}
      YAML
    end

    it "fails fast in every phase the grader runs in with true" do
      expect(fail_fast_phases(grader_with("true"))).to eq(%w[review landing])
    end

    it "fails fast only in the phases listed" do
      expect(fail_fast_phases(grader_with("[landing]"))).to eq(%w[landing])
      expect(fail_fast_phases(grader_with("landing"))).to eq(%w[landing])
    end

    it "leaves a grader that does not ask for it, or says false, unmarked" do
      expect(fail_fast_phases(grader_with("false"))).to be_nil
      expect(fail_fast_phases(parse("grade:\n  - name: tests\n    run: bin/rspec\n").grade.steps.sole)).to be_nil
    end

    it "rejects a phase the grader does not run in" do
      expect { grader_with("[ci]") }.to raise_error(described_class::ParseError, /fail_fast: names ci, which this grader does not run in/)
    end

    it "rejects anything but a boolean or phases" do
      [ "3", "[]", "{landing: true}" ].each do |value|
        expect { grader_with(value) }.to raise_error(described_class::ParseError, /fail_fast: must be true, false, or a phase or list of phases/)
      end
    end

    # A typed grader expands into a grade step per phase (focused in review,
    # the full suite at landing); only the steps that run in a listed phase
    # stop their round.
    it "marks only the expanded steps of a typed grader that run in a listed phase" do
      provider = Class.new do
        def self.grader_types(_context)
          [ %w[checks-focused review], %w[checks landing] ].map do |name, phase|
            SyrusYml::GradeStep.new(name: name, run: "bin/#{name}", ci: nil, phases: [ phase ], description: nil, required: true,
                                    timeout_minutes: 15, when_files_changed: nil, junit_output: nil, failures: "strict",
                                    base_retry: nil, deps: [])
          end
        end
      end
      register_ecosystem_provider(name: "phased-grader", provider:, implements: %i[grader_types], key: :phased)

      steps = parse(<<~YAML).grade.steps
        grade:
          - type: phased
            fail_fast: [landing]
      YAML

      expect(steps.to_h { |step| [ step.name, fail_fast_phases(step) ] }).to eq("checks-focused" => nil, "checks" => %w[landing])
    end
  end

  it "accepts the promotion grader phase (Workflows::Promotion's grade loop selects graders by it)" do
    config = parse(<<~YAML)
      grade:
        - name: promotion-check
          run: bin/promotion-check
          phases: [promotion]
    YAML

    expect(config.grade.steps.first.phases).to eq(%w[promotion])
  end

  it "accepts custom grader phases" do
    expect {
      parse(<<~YAML)
        grade:
          - name: tests
            run: bin/rspec
            phases: [review, production]
      YAML
    }.not_to raise_error
  end

  it "returns nil for when_files_changed when the key is absent" do
    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
    YAML

    expect(config.grade.steps.first.when_files_changed).to be_nil
  end

  it "rejects a non-array when_files_changed" do
    expect {
      parse(<<~YAML)
        grade:
          - name: website-build
            run: npm run build
            when_files_changed: "website/**"
      YAML
    }.to raise_error(described_class::ParseError, /when_files_changed: must be an array/)
  end

  it "parses optional grader descriptions" do
    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
          description: |
            Rejects regressions in the Rails suite.
    YAML

    expect(config.grade.steps.first.description).to eq("Rejects regressions in the Rails suite.")
  end

  it "parses an optional explicit grader display_name" do
    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
          display_name: Rails suite
    YAML

    expect(config.grade.steps.first.display_name).to eq("Rails suite")
  end

  it "defaults display_name to nil when absent" do
    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
    YAML

    expect(config.grade.steps.first.display_name).to be_nil
  end

  it "parses junit_output path when present" do
    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
          junit_output: tmp/rspec-results.xml
    YAML

    expect(config.grade.steps.first.junit_output).to eq("tmp/rspec-results.xml")
  end

  it "defaults junit_output to nil when absent" do
    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
    YAML

    expect(config.grade.steps.first.junit_output).to be_nil
  end

  it "parses legacy base_retry command shorthand when present" do
    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
          base_retry: bin/rspec-individual {files}
    YAML

    expect(config.grade.steps.first.base_retry).to eq(
      described_class::BaseRetry.new(strategy: "command", command: "bin/rspec-individual {files}")
    )
  end

  it "parses base_retry strategy mappings" do
    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
          base_retry:
            strategy: files_as_args
    YAML

    expect(config.grade.steps.first.base_retry).to eq(
      described_class::BaseRetry.new(strategy: "files_as_args", command: nil)
    )
  end

  it "parses full-command base_retry strategy for non-test graders" do
    config = parse(<<~YAML)
      grade:
        - name: website-build
          run: npm run website-build
          failures: allow_inherited
          base_retry:
            strategy: full_command
    YAML

    expect(config.grade.steps.first.base_retry).to eq(
      described_class::BaseRetry.new(strategy: "full_command", command: nil)
    )
  end

  it "defaults a custom allow_inherited grader with no base_retry to full_command" do
    config = parse(<<~YAML)
      grade:
        - name: work-engine-simulations
          run: bin/simulator
          failures: allow_inherited
    YAML

    expect(config.grade.steps.first.base_retry).to eq(
      described_class::BaseRetry.new(strategy: "full_command", command: nil)
    )
  end

  it "does not default base_retry for a strict custom grader" do
    config = parse(<<~YAML)
      grade:
        - name: eager-load
          run: bin/check-eager-load
    YAML

    expect(config.grade.steps.first.base_retry).to be_nil
  end

  it "does not default base_retry when the operator explicitly opts out with false" do
    config = parse(<<~YAML)
      grade:
        - name: work-engine-simulations
          run: bin/simulator
          failures: allow_inherited
          base_retry: false
    YAML

    expect(config.grade.steps.first.base_retry).to be_nil
  end

  it "does not default base_retry for a plugin-typed grader (the plugin owns its own base_retry decision)" do
    provider = Class.new do
      def self.grader_types(context)
        config = context.config
        default_failures = context.default_failures
        [
          SyrusYml::GradeStep.new(
            name: config["name"] || "example",
            run: "bin/example",
            ci: nil,
            phases: %w[review landing ci],
            description: nil,
            required: true,
            timeout_minutes: 15,
            when_files_changed: nil,
            junit_output: nil,
            failures: default_failures,
            base_retry: nil,
            deps: []
          )
        ]
      end
    end
    register_ecosystem_provider(name: "example-grader", provider:, implements: %i[grader_types], key: :example)

    config = parse(<<~YAML)
      grade:
        - type: example
          failures: allow_inherited
    YAML

    expect(config.grade.steps.first.base_retry).to be_nil
  end

  it "parses grade-level failures as the default for steps" do
    config = parse(<<~YAML)
      grade:
        failures: allow_inherited
        steps:
          - name: tests
            run: bin/rspec
    YAML

    expect(config.grade.failures).to eq("allow_inherited")
    expect(config.grade.steps.first.failures).to eq("allow_inherited")
  end

  it "parses step-level failures overrides" do
    config = parse(<<~YAML)
      grade:
        failures: allow_inherited
        steps:
          - name: eager-load
            run: bin/check-eager-load
            failures: strict
    YAML

    expect(config.grade.steps.first.failures).to eq("strict")
  end

  it "rejects invalid failures policies" do
    expect {
      parse(<<~YAML)
        grade:
          - name: tests
            run: bin/rspec
            failures: sometimes
      YAML
    }.to raise_error(described_class::ParseError, /failures: must be one of/)
  end

  it "clamps timeout_minutes above the hard ceiling with a warning" do
    expect(Rails.logger).to receive(:warn).with(/timeout_minutes 180 exceeds 150; clamping/)

    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
          timeout_minutes: 180
    YAML

    expect(config.grade.steps.first.timeout_minutes).to eq(150)
  end

  it "rejects non-positive grader timeout_minutes" do
    expect {
      parse(<<~YAML)
        grade:
          - name: tests
            run: bin/rspec
            timeout_minutes: 0
      YAML
    }.to raise_error(described_class::ParseError, /timeout_minutes: must be a positive integer/)
  end

  it "wraps non-finite grader timeout_minutes as parse errors" do
    expect {
      parse(<<~YAML)
        grade:
          - name: tests
            run: bin/rspec
            timeout_minutes: .nan
      YAML
    }.to raise_error(described_class::ParseError, /timeout_minutes: must be an integer/)
  end

  it "allows timeout_minutes up to the hard ceiling without clamping" do
    expect(Rails.logger).not_to receive(:warn)

    config = parse(<<~YAML)
      grade:
        - name: tests
          run: bin/rspec
          timeout_minutes: 150
    YAML

    expect(config.grade.steps.first.timeout_minutes).to eq(150)
  end

  it "clamps max_iterations below the lower bound with a warning" do
    expect(Rails.logger).to receive(:warn).with(/grade\.max_iterations 0 outside 1\.\.10; clamping/)

    config = parse(<<~YAML)
      grade:
        max_iterations: 0
        steps:
          - name: tests
            run: bin/rspec
    YAML

    expect(config.grade.max_iterations).to eq(1)
  end

  it "clamps max_iterations above the hard ceiling with a warning" do
    expect(Rails.logger).to receive(:warn).with(/grade\.max_iterations 12 outside 1\.\.10; clamping/)

    config = parse(<<~YAML)
      grade:
        max_iterations: 12
        steps:
          - name: tests
            run: bin/rspec
    YAML

    expect(config.grade.max_iterations).to eq(10)
  end

  it "rejects missing step names" do
    expect {
      parse(<<~YAML)
        grade:
          - run: bin/rspec
      YAML
    }.to raise_error(described_class::ParseError, /grade\.steps\[0\]\.name: is required/)
  end

  it "rejects duplicate step names" do
    expect {
      parse(<<~YAML)
        grade:
          - name: tests
            run: bin/rspec
          - name: tests
            run: bin/minitest
      YAML
    }.to raise_error(described_class::ParseError, /name: "tests" is duplicated/)
  end

  it "rejects names that are unsafe as path components" do
    expect {
      parse(<<~YAML)
        grade:
          - name: test/suite
            run: bin/rspec
      YAML
    }.to raise_error(described_class::ParseError, /must match/)
  end

  it "rejects missing run commands" do
    expect {
      parse(<<~YAML)
        grade:
          - name: tests
      YAML
    }.to raise_error(described_class::ParseError, /grade\.steps\[0\]\.run: is required/)
  end

  it "rejects non-array steps in full form" do
    expect {
      parse(<<~YAML)
        grade:
          steps: bin/rspec
      YAML
    }.to raise_error(described_class::ParseError, /grade\.steps: must be an array/)
  end

  it "rejects non-integer max_iterations" do
    expect {
      parse(<<~YAML)
        grade:
          max_iterations: many
          steps:
            - name: tests
              run: bin/rspec
      YAML
    }.to raise_error(described_class::ParseError, /grade\.max_iterations: must be an integer/)
  end

  it "ConfigError is a subclass of ParseError" do
    expect(described_class::ConfigError.ancestors).to include(described_class::ParseError)
  end

  describe ".workspace_root_for" do
    it "is the config's directory for a root config" do
      expect(described_class.workspace_root_for("/repo/.syrus.yml", nil)).to eq(Pathname.new("/repo"))
    end

    it "strips the declaring project's path for a nested config" do
      expect(described_class.workspace_root_for("/repo/plugins/x/.syrus.yml", "plugins/x")).to eq(Pathname.new("/repo"))
    end

    it "does not guess when the directory does not end in the project path" do
      expect(described_class.workspace_root_for("/repo/elsewhere/.syrus.yml", "plugins/x")).to be_nil
    end
  end

  describe "formatters: key" do
    it "parses formatters, normalizing a string or array of file globs" do
      config = parse(<<~YAML)
        formatters:
          - command: bin/rubocop -a
            files: "**/*.rb"
          - command: npx prettier --write
            files:
              - "**/*.ts"
              - "**/*.tsx"
      YAML

      expect(config.formatters.size).to eq(2)
      expect(config.formatters.first.command).to eq("bin/rubocop -a")
      expect(config.formatters.first.files).to eq([ "**/*.rb" ])
      expect(config.formatters.last.files).to eq([ "**/*.ts", "**/*.tsx" ])
    end

    it "defaults to nil when absent (Steps::Format runs no formatting at all)" do
      expect(parse("grade: []").formatters).to be_nil
    end

    it "requires a command and files" do
      expect { parse("formatters:\n  - files: '**/*.rb'\n") }
        .to raise_error(SyrusYml::ParseError, /command: is required/)
      expect { parse("formatters:\n  - command: bin/rubocop -a\n") }
        .to raise_error(SyrusYml::ParseError, /files: is required/)
    end

    it "rejects a non-array formatters value" do
      expect { parse("formatters: bin/rubocop") }
        .to raise_error(SyrusYml::ParseError, /formatters: must be an array/)
    end

    it "parses false (or the YAML off spelling) as an explicit disable, distinct from absent" do
      expect(parse("formatters: false").formatters).to be(false)
      expect(parse("formatters: off").formatters).to be(false)
    end

    it "parses an explicit empty array as [], distinct from the nil used for an absent key" do
      expect(parse("formatters: []").formatters).to eq([])
    end
  end

  describe "generated: key" do
    it "parses generated entries with sources, generates, and codegen_ignore" do
      config = parse(<<~YAML)
        generated:
          - command: buf generate
            sources: "proto/**/*.proto"
            generates:
              - "lib/proto/**/*.rb"
          - command: bin/rails db:schema:dump
            generates: "db/schema.rb"
            codegen_ignore: true
      YAML

      expect(config.generated.size).to eq(2)
      buf = config.generated.first
      expect(buf.command).to eq("buf generate")
      expect(buf.sources).to eq([ "proto/**/*.proto" ])
      expect(buf.generates).to eq([ "lib/proto/**/*.rb" ])
      expect(buf.codegen_ignore).to be(false)

      schema = config.generated.last
      expect(schema.generates).to eq([ "db/schema.rb" ])
      expect(schema.sources).to eq([])
      expect(schema.codegen_ignore).to be(true)
    end

    it "defaults to nil when absent (Steps::Generate no-ops)" do
      expect(parse("grade: []").generated).to be_nil
    end

    it "parses false (or the YAML off spelling) as an explicit disable, distinct from absent" do
      expect(parse("generated: false").generated).to be(false)
      expect(parse("generated: off").generated).to be(false)
    end

    it "rejects a non-array generated value" do
      expect { parse("generated: buf generate") }
        .to raise_error(SyrusYml::ParseError, /generated: must be an array/)
    end

    it "requires command and generates but allows omitting sources" do
      expect { parse("generated:\n  - generates: 'x.rb'\n") }
        .to raise_error(SyrusYml::ParseError, /command: is required/)
      expect { parse("generated:\n  - command: buf generate\n") }
        .to raise_error(SyrusYml::ParseError, /generates: is required/)

      config = parse("generated:\n  - command: buf generate\n    generates: 'x.rb'\n")
      expect(config.generated.first.sources).to eq([])
    end

    it "coerces codegen_ignore through Rails boolean semantics" do
      config = parse(<<~YAML)
        generated:
          - command: gen
            generates: "x.rb"
            codegen_ignore: "yes"
      YAML

      expect(config.generated.first.codegen_ignore).to be(true)
    end
  end

  describe "agent_insight" do
    it "returns nil when absent" do
      config = parse("prepare: []\n")

      expect(config.agent_insight).to be_nil
    end

    it "parses prepare opt-in through Rails boolean semantics" do
      config = parse(<<~YAML)
        agent_insight:
          prepare: "yes"
      YAML

      expect(config.agent_insight.prepare).to be(true)
    end

    it "rejects a non-mapping value" do
      expect { parse("agent_insight: true\n") }
        .to raise_error(described_class::ParseError, /agent_insight: must be a mapping/)
    end
  end

  describe "deploy.capabilities" do
    it "parses os like project.capabilities" do
      config = parse("deploy:\n  run: bin/deploy\n  capabilities:\n    os: macos\n")

      expect(config.deploy.capabilities.to_h).to include("os" => [ "macos" ])
    end

    it "defaults to nil" do
      expect(parse("deploy:\n  run: bin/deploy\n").deploy.capabilities).to be_nil
    end

    it "rejects keys other than os" do
      expect { parse("deploy:\n  run: bin/deploy\n  capabilities:\n    arch: arm64\n") }
        .to raise_error(described_class::ParseError, /deploy\.capabilities/)
    end
  end

  describe "deployment_stages: key" do
    it "parses stages with a fixed tag" do
      config = parse(<<~YAML)
        deployment_stages:
          - name: staging
            tag: staging
          - name: production
            label: "In Production"
            tag: production
      YAML

      stages = config.deployment_stages
      expect(stages.size).to eq(2)
      expect(stages[0]).to eq(described_class::DeploymentStage.new(name: "staging", label: "Staging", tag: "staging", tag_pattern: nil))
      expect(stages[1]).to eq(described_class::DeploymentStage.new(name: "production", label: "In Production", tag: "production", tag_pattern: nil))
    end

    it "parses stages with a tag_pattern" do
      config = parse(<<~YAML)
        deployment_stages:
          - name: canary
            tag_pattern: "deploy-canary-*"
      YAML

      stage = config.deployment_stages.first
      expect(stage.tag_pattern).to eq("deploy-canary-*")
      expect(stage.tag).to be_nil
    end

    it "defaults deployment stage scope to repository" do
      config = parse(<<~YAML)
        deployment_stages:
          - name: staging
            tag: staging
      YAML

      expect(config.deployment_stages.first.scope).to eq("repository")
    end

    it "accepts explicit repository-scoped deployment stages" do
      config = parse(<<~YAML)
        deployment_stages:
          - name: production
            scope: repository
            tag: production
      YAML

      expect(config.deployment_stages.first.scope).to eq("repository")
    end

    it "rejects project-scoped deployment stages until they have storage and polling semantics" do
      expect {
        parse(<<~YAML)
          deployment_stages:
            - name: ios_testflight
              scope: project
              project_id: ios
              tag: ios-testflight
        YAML
      }.to raise_error(described_class::ParseError, /deployment_stages\[0\]\.scope: must be repository/)
    end

    it "rejects project_id on repository-scoped deployment stages" do
      expect {
        parse(<<~YAML)
          deployment_stages:
            - name: mobile_internal
              scope: repository
              project_id: mobile
              tag: mobile-internal
        YAML
      }.to raise_error(described_class::ParseError, /deployment_stages\[0\]\.project_id: is reserved/)
    end

    it "defaults label to titleized name when label is omitted" do
      config = parse(<<~YAML)
        deployment_stages:
          - name: pre_release
            tag: pre-release
      YAML

      expect(config.deployment_stages.first.label).to eq("Pre Release")
    end

    it "returns empty array when deployment_stages is absent" do
      config = parse("prepare: []\n")
      expect(config.deployment_stages).to eq([])
    end

    it "rejects a non-array deployment_stages value" do
      expect { parse("deployment_stages: staging\n") }
        .to raise_error(described_class::ParseError, /deployment_stages: must be an array/)
    end

    it "rejects a stage with missing name" do
      expect {
        parse(<<~YAML)
          deployment_stages:
            - tag: staging
        YAML
      }.to raise_error(described_class::ParseError, /deployment_stages\[0\]\.name: is required/)
    end

    it "rejects a name with invalid characters" do
      expect {
        parse(<<~YAML)
          deployment_stages:
            - name: my-stage
              tag: my-tag
        YAML
      }.to raise_error(described_class::ParseError, /deployment_stages\[0\]\.name: must contain only alphanumeric characters and underscores/)
    end

    it "rejects duplicate stage names" do
      expect {
        parse(<<~YAML)
          deployment_stages:
            - name: staging
              tag: staging
            - name: staging
              tag: staging-v2
        YAML
      }.to raise_error(described_class::ParseError, /"staging" is duplicated/)
    end

    it "rejects a stage with neither tag nor tag_pattern" do
      expect {
        parse(<<~YAML)
          deployment_stages:
            - name: staging
        YAML
      }.to raise_error(described_class::ParseError, /must specify either 'tag' or 'tag_pattern'/)
    end

    it "rejects a stage with both tag and tag_pattern" do
      expect {
        parse(<<~YAML)
          deployment_stages:
            - name: staging
              tag: staging
              tag_pattern: "deploy-staging-*"
        YAML
      }.to raise_error(described_class::ParseError, /cannot specify both 'tag' and 'tag_pattern'/)
    end

    it "rejects a non-mapping stage entry" do
      expect {
        parse(<<~YAML)
          deployment_stages:
            - staging
        YAML
      }.to raise_error(described_class::ParseError, /deployment_stages\[0\]: must be a mapping/)
    end

    it "parses the three stages declared in .syrus.yml for this repository" do
      config = parse(<<~YAML)
        deployment_stages:
          - name: staging
            label: "On Staging"
            tag: staging
          - name: production
            label: "In Production"
            tag: production
          - name: public
            label: "Released to Public"
            tag: release
      YAML

      stages = config.deployment_stages
      expect(stages.size).to eq(3)
      expect(stages[0]).to eq(described_class::DeploymentStage.new(name: "staging", label: "On Staging", tag: "staging", tag_pattern: nil))
      expect(stages[1]).to eq(described_class::DeploymentStage.new(name: "production", label: "In Production", tag: "production", tag_pattern: nil))
      expect(stages[2]).to eq(described_class::DeploymentStage.new(name: "public", label: "Released to Public", tag: "release", tag_pattern: nil))
    end
  end

  describe "preview: key" do
    it "parses a full preview block" do
      config = parse(<<~YAML)
        preview:
          start: "bin/rails server -p $PORT"
          setup:
            - "bundle install"
            - "npm ci"
          seed: "bin/rails db:seed"
          health_check: "/health"
          health_check_timeout_seconds: 120
          logs:
            - log/development.log
          env:
            RAILS_ENV: development
            DATABASE_URL: sqlite3:db/preview.sqlite3
          unset_env:
            - CACHE_DATABASE_URL
            - QUEUE_DATABASE_URL
      YAML

      expect(config.preview.start).to eq("bin/rails server -p $PORT")
      expect(config.preview.setup).to eq([ "bundle install", "npm ci" ])
      expect(config.preview.seed).to eq("bin/rails db:seed")
      expect(config.preview.health_check).to eq("/health")
      expect(config.preview.health_check_timeout_seconds).to eq(120)
      expect(config.preview.logs).to eq([ "log/development.log" ])
      expect(config.preview.env).to eq(
        "RAILS_ENV" => "development",
        "DATABASE_URL" => "sqlite3:db/preview.sqlite3"
      )
      expect(config.preview.unset_env).to eq(%w[ CACHE_DATABASE_URL QUEUE_DATABASE_URL ])
    end

    it "returns nil when preview key is absent" do
      expect(parse("grade: []").preview).to be_nil
    end

    it "defaults health_check to / when omitted" do
      config = parse(<<~YAML)
        preview:
          start: "node server.js"
      YAML

      expect(config.preview.health_check).to eq("/")
    end

    it "defaults setup, seed, and logs to []/nil/[] when omitted" do
      config = parse(<<~YAML)
        preview:
          start: "node server.js"
      YAML

      expect(config.preview.setup).to eq([])
      expect(config.preview.seed).to be_nil
      expect(config.preview.health_check_timeout_seconds).to be_nil
      expect(config.preview.logs).to eq([])
      expect(config.preview.env).to eq({})
      expect(config.preview.unset_env).to eq([])
    end

    it "rejects a non-positive preview health-check timeout" do
      expect {
        parse("preview:\n  start: node server.js\n  health_check_timeout_seconds: 0\n")
      }.to raise_error(SyrusYml::ParseError, /preview\.health_check_timeout_seconds/)
    end

    it "accepts a single unset_env string" do
      config = parse(<<~YAML)
        preview:
          start: "node server.js"
          unset_env: DATABASE_URL
      YAML

      expect(config.preview.unset_env).to eq([ "DATABASE_URL" ])
    end

    it "accepts a single setup string" do
      config = parse(<<~YAML)
        preview:
          start: "node server.js"
          setup: npm ci
      YAML

      expect(config.preview.setup).to eq([ "npm ci" ])
    end

    it "rejects YAML aliases" do
      expect {
        parse(<<~YAML)
          prepare: &prepare_commands
            - bundle install
          preview:
            setup: *prepare_commands
            start: "node server.js"
        YAML
      }.to raise_error(described_class::ParseError, /YAML parse error.*Alias/)
    end

    it "rejects a non-array preview setup" do
      expect {
        parse("preview:\n  start: node server.js\n  setup:\n    command: npm ci\n")
      }.to raise_error(SyrusYml::ParseError, /preview\.setup/)
    end

    it "rejects a preview block with no start command" do
      expect {
        parse("preview:\n  seed: bin/seed\n")
      }.to raise_error(SyrusYml::ParseError, /preview\.start/)
    end

    it "rejects a non-mapping preview value" do
      expect {
        parse("preview: true\n")
      }.to raise_error(SyrusYml::ParseError, /preview.*mapping/)
    end

    it "rejects a non-mapping preview env" do
      expect {
        parse("preview:\n  start: node server.js\n  env: []\n")
      }.to raise_error(SyrusYml::ParseError, /preview\.env.*mapping/)
    end

    it "rejects a non-array preview unset_env" do
      expect {
        parse("preview:\n  start: node server.js\n  unset_env:\n    DATABASE_URL: true\n")
      }.to raise_error(SyrusYml::ParseError, /preview\.unset_env/)
    end
  end

  describe "visual_review: key" do
    it "returns nil when visual_review key is absent" do
      expect(parse("grade: []").visual_review).to be_nil
    end

    it "parses a full visual_review block" do
      config = parse(<<~YAML)
        visual_review:
          enabled: true
          rounds: 2
          when_files_changed:
            - "app/frontend/**/*"
            - "app/views/**/*"
          seed_notes: "Log in as demo@example.com / password to reach the dashboard."
          required: true
      YAML

      expect(config.visual_review.enabled).to be true
      expect(config.visual_review.rounds).to eq(2)
      expect(config.visual_review.when_files_changed).to eq([
        "app/frontend/**/*",
        "app/views/**/*"
      ])
      expect(config.visual_review.seed_notes).to eq("Log in as demo@example.com / password to reach the dashboard.")
      expect(config.visual_review.required).to be(true)
    end

    it "defaults enabled to nil (defers to the instance-wide Feature default), rounds to 1, when_files_changed to nil, seed_notes to nil, and required to false when omitted" do
      config = parse(<<~YAML)
        visual_review: {}
      YAML

      expect(config.visual_review.enabled).to be_nil
      expect(config.visual_review.rounds).to eq(1)
      expect(config.visual_review.when_files_changed).to be_nil
      expect(config.visual_review.seed_notes).to be_nil
      expect(config.visual_review.required).to be(false)
    end

    it "leaves enabled nil when the block is present but the enabled key is omitted, even with other keys set" do
      config = parse(<<~YAML)
        visual_review:
          rounds: 2
          seed_notes: "Log in as demo@example.com / password."
      YAML

      expect(config.visual_review.enabled).to be_nil
      expect(config.visual_review.rounds).to eq(2)
    end

    it "records an explicit enabled: false repo override distinctly from an omitted key" do
      config = parse(<<~YAML)
        visual_review:
          enabled: false
      YAML

      expect(config.visual_review.enabled).to be false
    end

    it "casts an unrecognized non-boolean enabled value to true, not nil" do
      config = parse(<<~YAML)
        visual_review:
          enabled: maybe
      YAML

      expect(config.visual_review.enabled).to be true
    end

    it "clamps visual_review rounds above the hard ceiling with a warning" do
      expect(Rails.logger).to receive(:warn).with(/visual_review\.rounds 12 outside 0\.\.10; clamping/)

      config = parse(<<~YAML)
        visual_review:
          enabled: true
          rounds: 12
      YAML

      expect(config.visual_review.rounds).to eq(10)
    end

    it "clamps negative visual_review rounds with a warning" do
      expect(Rails.logger).to receive(:warn).with(/visual_review\.rounds -1 outside 0\.\.10; clamping/)

      config = parse(<<~YAML)
        visual_review:
          rounds: -1
      YAML

      expect(config.visual_review.rounds).to eq(0)
    end

    it "rejects non-integer visual_review rounds" do
      expect {
        parse(<<~YAML)
          visual_review:
            rounds: many
        YAML
      }.to raise_error(SyrusYml::ParseError, /visual_review\.rounds: must be an integer/)
    end

    it "rejects a non-mapping visual_review value" do
      expect {
        parse("visual_review: true\n")
      }.to raise_error(SyrusYml::ParseError, /visual_review: must be a mapping/)
    end

    it "rejects a non-array visual_review when_files_changed" do
      expect {
        parse("visual_review:\n  when_files_changed: \"app/frontend/**/*\"\n")
      }.to raise_error(SyrusYml::ParseError, /visual_review\.when_files_changed: must be an array/)
    end

    it "strips blank entries from visual_review when_files_changed" do
      config = parse(<<~YAML)
        visual_review:
          when_files_changed:
            - "app/frontend/**/*"
            - "   "
            - ""
      YAML

      expect(config.visual_review.when_files_changed).to eq([ "app/frontend/**/*" ])
    end

    it "treats a blank seed_notes as nil" do
      config = parse(<<~YAML)
        visual_review:
          seed_notes: "   "
      YAML

      expect(config.visual_review.seed_notes).to be_nil
    end
  end

  describe "deploy: key" do
    it "returns nil when deploy key is absent" do
      expect(parse("grade: []").deploy).to be_nil
    end

    it "parses a full deploy block" do
      config = parse(<<~YAML)
        deploy:
          mode: continuous
          run: bin/deploy
          allow_unapproved: true
          min_interval_minutes: 15
      YAML

      expect(config.deploy.mode).to eq("continuous")
      expect(config.deploy.run).to eq("bin/deploy")
      expect(config.deploy.allow_unapproved).to eq(true)
      expect(config.deploy.min_interval_minutes).to eq(15)
    end

    it "defaults mode to manual, allow_unapproved to false, and min_interval_minutes to nil" do
      config = parse(<<~YAML)
        deploy:
          run: bin/deploy
      YAML

      expect(config.deploy.mode).to eq("manual")
      expect(config.deploy.allow_unapproved).to eq(false)
      expect(config.deploy.min_interval_minutes).to be_nil
    end

    it "parses deploy.credentials with env and file_env targets" do
      config = parse(<<~YAML)
        deploy:
          run: bin/deploy
          credentials:
            - name: token
              credential: asc-token
              type: credential_store.generic
              env: ASC_TOKEN
              purpose: deploy
            - credential: asc-key
              type: credential_store.generic
              file_env: ASC_KEY_FILE
              target:
                host: appstoreconnect.apple.com
      YAML

      env_req, file_req = config.deploy.credentials
      expect(env_req).to have_attributes(name: "token", credential: "asc-token", env: "ASC_TOKEN", file_env: nil, purpose: "deploy")
      expect(file_req).to have_attributes(credential: "asc-key", env: nil, file_env: "ASC_KEY_FILE", target: { "host" => "appstoreconnect.apple.com" })
    end

    it "defaults deploy.credentials to an empty list" do
      expect(parse("deploy:\n  run: bin/deploy\n").deploy.credentials).to eq([])
    end

    it "rejects malformed deploy.credentials" do
      base = { "credential" => "c", "type" => "credential_store.generic" }
      bad = {
        "must be an array" => "nope",
        "exactly one of env or file_env" => [ base ],
        "exactly one of env or file_env " => [ base.merge("env" => "A_B", "file_env" => "C_D") ],
        "ENV variable name" => [ base.merge("env" => "lower") ],
        "duplicate ENV variable" => [ base.merge("env" => "A_B"), base.merge("env" => "A_B") ],
        "wrapper: is not supported" => [ base.merge("env" => "A_B", "wrapper" => "exec") ],
        "deploy.credentials[1].credential: is required" => [ base.merge("env" => "A_B"), { "type" => "credential_store.generic", "env" => "C_D" } ],
        "must be a credential handle, not secret material" => [ base.merge("credential" => "a" * 45, "env" => "A_B") ]
      }

      bad.each do |message, credentials|
        yaml = { "deploy" => { "run" => "bin/deploy", "credentials" => credentials } }.to_yaml
        expect { parse(yaml) }.to raise_error(SyrusYml::ParseError, /#{Regexp.escape(message.strip)}/)
      end
    end

    it "parses deploy.trigger, defaulting to syrus_landing" do
      expect(parse("deploy:\n  run: bin/deploy\n").deploy.triggers).to eq(%w[syrus_landing])
      expect(parse("deploy:\n  run: bin/deploy\n  trigger: push\n").deploy.triggers).to eq(%w[push])
      expect(parse("deploy:\n  run: bin/deploy\n  trigger: [syrus_landing, push]\n").deploy.triggers).to eq(%w[syrus_landing push])
    end

    it "rejects an unknown deploy.trigger" do
      expect { parse("deploy:\n  run: bin/deploy\n  trigger: [nightly]\n") }
        .to raise_error(SyrusYml::ParseError, /deploy.trigger/)
    end

    it "rejects a non-mapping deploy value" do
      expect {
        parse("deploy: true\n")
      }.to raise_error(SyrusYml::ParseError, /deploy.*mapping/)
    end

    it "rejects a deploy block with no run command" do
      expect {
        parse("deploy:\n  mode: manual\n")
      }.to raise_error(SyrusYml::ParseError, /deploy\.run: is required/)
    end

    it "rejects a blank run command" do
      expect {
        parse("deploy:\n  run: \"   \"\n")
      }.to raise_error(SyrusYml::ParseError, /deploy\.run: is required/)
    end

    it "rejects an invalid mode" do
      expect {
        parse("deploy:\n  run: bin/deploy\n  mode: eventually\n")
      }.to raise_error(SyrusYml::ParseError, /deploy\.mode: must be one of manual, continuous/)
    end

    it "accepts mode: manual explicitly" do
      config = parse("deploy:\n  run: bin/deploy\n  mode: manual\n")

      expect(config.deploy.mode).to eq("manual")
    end

    it "defaults deploy.timeout_minutes to 15" do
      expect(parse("deploy:\n  run: bin/deploy\n").deploy.timeout_minutes).to eq(15)
    end

    it "parses a configured deploy.timeout_minutes" do
      expect(parse("deploy:\n  run: bin/deploy\n  timeout_minutes: 45\n").deploy.timeout_minutes).to eq(45)
    end

    [ "0", "-5", "soon", "1.5" ].each do |bad|
      it "rejects deploy.timeout_minutes: #{bad}" do
        expect {
          parse("deploy:\n  run: bin/deploy\n  timeout_minutes: #{bad}\n")
        }.to raise_error(SyrusYml::ParseError, /deploy\.timeout_minutes: must be a positive integer/)
      end
    end

    it "rejects a non-positive min_interval_minutes" do
      expect {
        parse("deploy:\n  run: bin/deploy\n  min_interval_minutes: 0\n")
      }.to raise_error(SyrusYml::ParseError, /deploy\.min_interval_minutes: must be a positive integer/)
    end

    it "rejects a negative min_interval_minutes" do
      expect {
        parse("deploy:\n  run: bin/deploy\n  min_interval_minutes: -5\n")
      }.to raise_error(SyrusYml::ParseError, /deploy\.min_interval_minutes: must be a positive integer/)
    end

    it "rejects a non-integer min_interval_minutes" do
      expect {
        parse("deploy:\n  run: bin/deploy\n  min_interval_minutes: soon\n")
      }.to raise_error(SyrusYml::ParseError, /deploy\.min_interval_minutes: must be a positive integer/)
    end
  end

  describe "delivery: key" do
    describe "backward-compatible default (no delivery: section)" do
      it "normalizes to one default track with no explicit branch, review/landing/ci/ci grade phases, and everything else disabled" do
        config = parse("grade: []")

        expect(config.raw_delivery).to be_nil
        expect(config.delivery.tracks.keys).to eq([ "default" ])

        default_track = config.delivery.tracks.fetch("default")
        expect(default_track.name).to eq("default")
        expect(default_track.branch).to be_nil
        expect(default_track.review_grade_phase).to eq("review")
        expect(default_track.landing_grade_phase).to eq("landing")
        expect(default_track.ci_failure_grade_phase).to eq("ci")
        expect(default_track.branch_health_grade_phase).to eq("ci")
        expect(default_track.after_landing_sync_to).to be_nil

        expect(config.delivery.promotion.enabled).to be(false)
        expect(config.delivery.hotfix_sync.enabled).to be(false)
        expect(config.delivery.upstream_export.enabled).to be(false)
        expect(config.delivery.ref_movement_actions).to eq({})
      end
    end

    describe "tracks" do
      it "rejects a consumed track phase that no grader declares" do
        expect {
          parse(<<~YAML)
            grade:
              steps:
                - name: tests
                  run: bin/test
                  phases: [review]
            delivery:
              tracks:
                default:
                  grade_phases:
                    review: review_minimal
          YAML
        }.to raise_error(
          SyrusYml::ParseError,
          /delivery\.tracks\.default\.grade_phases\.review.*review_minimal.*not declared/
        )
      end

      it "rejects an undeclared branch health phase" do
        expect {
          parse(<<~YAML)
            grade:
              steps:
                - name: tests
                  run: bin/test
                  phases: [review, landing, ci]
            delivery:
              tracks:
                default:
                  grade_phases:
                    branch_health: health_minimal
          YAML
        }.to raise_error(
          SyrusYml::ParseError,
          /delivery\.tracks\.default\.grade_phases\.branch_health.*health_minimal.*not declared/
        )
      end

      it "rejects an explicitly selected built-in phase that no grader declares" do
        expect {
          parse(<<~YAML)
            grade:
              steps:
                - name: tests
                  run: bin/test
                  phases: [review, landing]
            delivery:
              tracks:
                default:
                  grade_phases:
                    landing: promotion
          YAML
        }.to raise_error(
          SyrusYml::ParseError,
          /delivery\.tracks\.default\.grade_phases\.landing.*promotion.*not declared/
        )
      end

      it "accepts custom consumed track phases declared by graders" do
        config = parse(<<~YAML)
          grade:
            steps:
              - name: quick
                run: bin/quick
                phases: [review_minimal, landing_minimal, health_minimal]
          delivery:
            tracks:
              default:
                grade_phases:
                  review: review_minimal
                  landing: landing_minimal
                  branch_health: health_minimal
        YAML

        track = config.delivery.tracks.fetch("default")
        expect(track.review_grade_phase).to eq("review_minimal")
        expect(track.landing_grade_phase).to eq("landing_minimal")
        expect(track.branch_health_grade_phase).to eq("health_minimal")
      end

      it "parses an explicit tracks block, defaulting omitted grade phases" do
        config = parse(<<~YAML)
          grade:
            steps:
              - name: custom-phases
                run: bin/test
                phases: [review_minimal, landing_minimal, promotion]
          delivery:
            tracks:
              default:
                branch: develop
                grade_phases:
                  review: review_minimal
                  landing: landing_minimal
              hotfix:
                branch: main
                grade_phases:
                  review: review_minimal
                  landing: promotion
                after_landing:
                  sync_to: default
        YAML

        expect(config.raw_delivery.tracks.keys).to eq(%w[default hotfix])

        default_track = config.delivery.tracks.fetch("default")
        expect(default_track.branch).to eq("develop")
        expect(default_track.review_grade_phase).to eq("review_minimal")
        expect(default_track.landing_grade_phase).to eq("landing_minimal")
        expect(default_track.ci_failure_grade_phase).to eq("ci")
        expect(default_track.branch_health_grade_phase).to eq("ci")

        hotfix_track = config.delivery.tracks.fetch("hotfix")
        expect(hotfix_track.branch).to eq("main")
        expect(hotfix_track.landing_grade_phase).to eq("promotion")
        expect(hotfix_track.after_landing_sync_to).to eq("default")
      end

      it "requires a delivery: section's explicit tracks to include a default track" do
        expect {
          parse("delivery:\n  tracks:\n    hotfix:\n      branch: main\n")
        }.to raise_error(SyrusYml::ParseError, /delivery\.tracks: must include a "default" track/)
      end

      it "rejects a non-mapping tracks value" do
        expect {
          parse("delivery:\n  tracks: nope\n")
        }.to raise_error(SyrusYml::ParseError, /delivery\.tracks: must be a mapping/)
      end

      it "rejects a non-mapping track entry" do
        expect {
          parse("delivery:\n  tracks:\n    default: nope\n")
        }.to raise_error(SyrusYml::ParseError, /delivery\.tracks\.default: must be a mapping/)
      end

      it "rejects a track name with invalid characters" do
        expect {
          parse("delivery:\n  tracks:\n    \"bad name\":\n      branch: main\n    default:\n      branch: main\n")
        }.to raise_error(SyrusYml::ParseError, /name must match/)
      end

      it "rejects a non-mapping grade_phases value" do
        expect {
          parse("delivery:\n  tracks:\n    default:\n      grade_phases: nope\n")
        }.to raise_error(SyrusYml::ParseError, /delivery\.tracks\.default\.grade_phases: must be a mapping/)
      end

      it "rejects a non-mapping after_landing value" do
        expect {
          parse("delivery:\n  tracks:\n    default:\n      after_landing: nope\n")
        }.to raise_error(SyrusYml::ParseError, /delivery\.tracks\.default\.after_landing: must be a mapping/)
      end

      it "defaults a track's branch to nil when omitted, for DeliveryPolicy to resolve from the repository" do
        config = parse("delivery:\n  tracks:\n    default: {}\n")

        expect(config.delivery.tracks.fetch("default").branch).to be_nil
      end
    end

    describe "promotion" do
      it "parses a full promotion block" do
        config = parse(<<~YAML)
          delivery:
            promotion:
              enabled: true
              mode: auto_pr
              approval_required: false
              grade_phases: [promotion]
              repair_skill: integrate_release_branch
        YAML

        expect(config.delivery.promotion.enabled).to be(true)
        expect(config.delivery.promotion.mode).to eq("auto_pr")
        expect(config.delivery.promotion.approval_required).to be(false)
        expect(config.delivery.promotion.grade_phases).to eq([ "promotion" ])
        expect(config.delivery.promotion.repair_skill).to eq("integrate_release_branch")
      end

      it "defaults mode to auto_pr and enabled/approval_required to false" do
        config = parse("delivery:\n  promotion: {}\n")

        expect(config.delivery.promotion.enabled).to be(false)
        expect(config.delivery.promotion.mode).to eq("auto_pr")
        expect(config.delivery.promotion.approval_required).to be(false)
        expect(config.delivery.promotion.grade_phases).to eq([])
      end

      it "accepts a single grade_phases string" do
        config = parse("delivery:\n  promotion:\n    grade_phases: promotion\n")

        expect(config.delivery.promotion.grade_phases).to eq([ "promotion" ])
      end

      it "rejects a non-mapping promotion value" do
        expect {
          parse("delivery:\n  promotion: true\n")
        }.to raise_error(SyrusYml::ParseError, /delivery\.promotion: must be a mapping/)
      end

      it "rejects an invalid promotion mode" do
        expect {
          parse("delivery:\n  promotion:\n    mode: whenever\n")
        }.to raise_error(SyrusYml::ParseError, /delivery\.promotion\.mode: must be one of direct, auto_pr, manual_pr/)
      end
    end

    describe "hotfix_sync" do
      it "parses a full hotfix_sync block" do
        config = parse(<<~YAML)
          delivery:
            hotfix_sync:
              enabled: true
              direction: release_to_development
              mode: auto
              grade_phases: [promotion]
              repair_skill: backport_release_hotfix
        YAML

        expect(config.delivery.hotfix_sync.enabled).to be(true)
        expect(config.delivery.hotfix_sync.direction).to eq("release_to_development")
        expect(config.delivery.hotfix_sync.mode).to eq("auto")
        expect(config.delivery.hotfix_sync.grade_phases).to eq([ "promotion" ])
        expect(config.delivery.hotfix_sync.repair_skill).to eq("backport_release_hotfix")
      end

      it "defaults direction to release_to_development and mode to auto" do
        config = parse("delivery:\n  hotfix_sync:\n    enabled: true\n")

        expect(config.delivery.hotfix_sync.direction).to eq("release_to_development")
        expect(config.delivery.hotfix_sync.mode).to eq("auto")
      end

      it "rejects a non-mapping hotfix_sync value" do
        expect {
          parse("delivery:\n  hotfix_sync: true\n")
        }.to raise_error(SyrusYml::ParseError, /delivery\.hotfix_sync: must be a mapping/)
      end

      it "rejects an invalid direction" do
        expect {
          parse("delivery:\n  hotfix_sync:\n    direction: sideways\n")
        }.to raise_error(SyrusYml::ParseError, /delivery\.hotfix_sync\.direction: must be one of release_to_development/)
      end

      it "rejects an invalid mode" do
        expect {
          parse("delivery:\n  hotfix_sync:\n    mode: whenever\n")
        }.to raise_error(SyrusYml::ParseError, /delivery\.hotfix_sync\.mode: must be one of auto, auto_pr, manual_pr/)
      end
    end

    describe "upstream_export" do
      it "parses a full upstream_export block" do
        config = parse(<<~YAML)
          delivery:
            upstream_export:
              enabled: true
              mode: per_job_pr
              after_local_approval: true
              target: upstream_intake
        YAML

        expect(config.delivery.upstream_export.enabled).to be(true)
        expect(config.delivery.upstream_export.mode).to eq("per_job_pr")
        expect(config.delivery.upstream_export.after_local_approval).to be(true)
        expect(config.delivery.upstream_export.target).to eq("upstream_intake")
      end

      it "defaults mode to per_job_pr and after_local_approval to true" do
        config = parse("delivery:\n  upstream_export:\n    enabled: true\n")

        expect(config.delivery.upstream_export.mode).to eq("per_job_pr")
        expect(config.delivery.upstream_export.after_local_approval).to be(true)
      end

      it "rejects a non-mapping upstream_export value" do
        expect {
          parse("delivery:\n  upstream_export: true\n")
        }.to raise_error(SyrusYml::ParseError, /delivery\.upstream_export: must be a mapping/)
      end

      it "rejects an invalid mode" do
        expect {
          parse("delivery:\n  upstream_export:\n    mode: telepathy\n")
        }.to raise_error(SyrusYml::ParseError, /delivery\.upstream_export\.mode: must be one of per_job_pr, branch_pr/)
      end
    end

    describe "ref_movement_actions" do
      it "parses a full ref_movement_actions block" do
        config = parse(<<~YAML)
          delivery:
            ref_movement_actions:
              send_job_upstream:
                enabled: true
                source: { kind: job_branch }
                target: { kind: upstream_intake }
                mode: manual_pr
                grade_phases: [promotion]
              promote_development:
                enabled: true
                source: { kind: track, name: default }
                target: { kind: branch, name: main }
                mode: auto_pr
        YAML

        actions = config.delivery.ref_movement_actions
        expect(actions.keys).to eq(%w[send_job_upstream promote_development])

        send_job_upstream = actions.fetch("send_job_upstream")
        expect(send_job_upstream.enabled).to be(true)
        expect(send_job_upstream.source).to eq(described_class::DeliveryRefEndpoint.new(kind: "job_branch", name: nil))
        expect(send_job_upstream.target).to eq(described_class::DeliveryRefEndpoint.new(kind: "upstream_intake", name: nil))
        expect(send_job_upstream.mode).to eq("manual_pr")
        expect(send_job_upstream.grade_phases).to eq([ "promotion" ])

        promote_development = actions.fetch("promote_development")
        expect(promote_development.source).to eq(described_class::DeliveryRefEndpoint.new(kind: "track", name: "default"))
        expect(promote_development.target).to eq(described_class::DeliveryRefEndpoint.new(kind: "branch", name: "main"))
      end

      it "defaults enabled to false when omitted" do
        config = parse(<<~YAML)
          delivery:
            ref_movement_actions:
              send_job_upstream:
                source: { kind: job_branch }
                target: { kind: upstream_intake }
                mode: manual_pr
        YAML

        expect(config.delivery.ref_movement_actions.fetch("send_job_upstream").enabled).to be(false)
      end

      it "rejects a non-mapping ref_movement_actions value" do
        expect {
          parse("delivery:\n  ref_movement_actions: nope\n")
        }.to raise_error(SyrusYml::ParseError, /delivery\.ref_movement_actions: must be a mapping/)
      end

      it "rejects an action missing mode" do
        expect {
          parse(<<~YAML)
            delivery:
              ref_movement_actions:
                send_job_upstream:
                  source: { kind: job_branch }
                  target: { kind: upstream_intake }
          YAML
        }.to raise_error(SyrusYml::ParseError, /send_job_upstream\.mode: is required/)
      end

      it "rejects an action with an invalid mode" do
        expect {
          parse(<<~YAML)
            delivery:
              ref_movement_actions:
                send_job_upstream:
                  source: { kind: job_branch }
                  target: { kind: upstream_intake }
                  mode: telepathically
          YAML
        }.to raise_error(SyrusYml::ParseError, /send_job_upstream\.mode: must be one of direct, auto_pr, manual_pr/)
      end

      it "rejects an action missing a source" do
        expect {
          parse(<<~YAML)
            delivery:
              ref_movement_actions:
                send_job_upstream:
                  target: { kind: upstream_intake }
                  mode: manual_pr
          YAML
        }.to raise_error(SyrusYml::ParseError, /send_job_upstream\.source: is required/)
      end

      it "rejects a source/target missing a kind" do
        expect {
          parse(<<~YAML)
            delivery:
              ref_movement_actions:
                send_job_upstream:
                  source: { name: default }
                  target: { kind: upstream_intake }
                  mode: manual_pr
          YAML
        }.to raise_error(SyrusYml::ParseError, /send_job_upstream\.source\.kind: is required/)
      end
    end

    it "rejects a non-mapping delivery value" do
      expect {
        parse("delivery: true\n")
      }.to raise_error(SyrusYml::ParseError, /delivery: must be a mapping/)
    end

    it "parses the full Story 2 example from the delivery tracks plan" do
      config = parse(<<~YAML)
        grade:
          steps:
            - name: custom-phases
              run: bin/test
              phases: [review_minimal, landing_minimal, promotion]
        delivery:
          tracks:
            default:
              branch: develop
              grade_phases:
                review: review_minimal
                landing: landing_minimal
            hotfix:
              branch: main
              grade_phases:
                review: review_minimal
                landing: promotion
              after_landing:
                sync_to: default

          promotion:
            enabled: true
            mode: auto_pr
            approval_required: false
            repair_skill: integrate_release_branch

          hotfix_sync:
            enabled: true
            direction: release_to_development
            mode: auto
            repair_skill: backport_release_hotfix
      YAML

      expect(config.delivery.tracks.keys).to eq(%w[default hotfix])
      expect(config.delivery.promotion.enabled).to be(true)
      expect(config.delivery.hotfix_sync.enabled).to be(true)
      expect(config.delivery.upstream_export.enabled).to be(false)
      expect(config.delivery.ref_movement_actions).to eq({})
    end
  end

  describe "approval: key" do
    it "returns nil when the approval key is absent -- use current approval behavior" do
      expect(parse("grade: []").approval).to be_nil
    end

    it "parses approval.job.required.owner" do
      config = parse(<<~YAML)
        approval:
          job:
            required:
              owner: true
      YAML

      expect(config.approval.job.owner_required).to be(true)
      expect(config.approval.job.peer_count).to be_nil
      expect(config.approval.promotion).to be_nil
    end

    it "parses approval.job.required.owner and peer_count together" do
      config = parse(<<~YAML)
        approval:
          job:
            required:
              owner: true
              peer_count: 1
      YAML

      expect(config.approval.job.owner_required).to be(true)
      expect(config.approval.job.peer_count).to eq(1)
    end

    it "parses approval.promotion.required.maintainer_count" do
      config = parse(<<~YAML)
        approval:
          job:
            required:
              owner: true
              peer_count: 1
          promotion:
            required:
              maintainer_count: 1
      YAML

      expect(config.approval.promotion.maintainer_count).to eq(1)
    end

    it "leaves owner_required nil when approval.job has no required.owner key" do
      config = parse(<<~YAML)
        approval:
          job:
            required:
              peer_count: 2
      YAML

      expect(config.approval.job.owner_required).to be_nil
      expect(config.approval.job.peer_count).to eq(2)
    end

    it "leaves job and promotion nil when approval: is an empty mapping" do
      config = parse("approval: {}\n")

      expect(config.approval.job).to be_nil
      expect(config.approval.promotion).to be_nil
    end

    it "rejects a non-mapping approval value" do
      expect {
        parse("approval: true\n")
      }.to raise_error(SyrusYml::ParseError, /approval: must be a mapping/)
    end

    it "rejects a non-mapping approval.job value" do
      expect {
        parse("approval:\n  job: true\n")
      }.to raise_error(SyrusYml::ParseError, /approval\.job: must be a mapping/)
    end

    it "rejects a non-mapping approval.job.required value" do
      expect {
        parse("approval:\n  job:\n    required: true\n")
      }.to raise_error(SyrusYml::ParseError, /approval\.job\.required: must be a mapping/)
    end

    it "rejects a negative peer_count" do
      expect {
        parse("approval:\n  job:\n    required:\n      peer_count: -1\n")
      }.to raise_error(SyrusYml::ParseError, /approval\.job\.required\.peer_count: must not be negative/)
    end

    it "rejects a non-integer peer_count" do
      expect {
        parse("approval:\n  job:\n    required:\n      peer_count: soon\n")
      }.to raise_error(SyrusYml::ParseError, /approval\.job\.required\.peer_count: must be an integer/)
    end

    it "rejects a non-mapping approval.promotion value" do
      expect {
        parse("approval:\n  promotion: true\n")
      }.to raise_error(SyrusYml::ParseError, /approval\.promotion: must be a mapping/)
    end

    it "rejects a negative maintainer_count" do
      expect {
        parse("approval:\n  promotion:\n    required:\n      maintainer_count: -1\n")
      }.to raise_error(SyrusYml::ParseError, /approval\.promotion\.required\.maintainer_count: must not be negative/)
    end
  end

  describe "external_prs: key" do
    it "returns nil when the external_prs key is absent -- every ingested PR stays external_unknown" do
      expect(parse("grade: []").external_prs).to be_nil
    end

    it "defaults ingest.enabled to false when external_prs.ingest is an empty mapping" do
      config = parse("external_prs:\n  ingest: {}\n")

      expect(config.external_prs.ingest.enabled).to be(false)
    end

    it "defaults ingest.enabled to false when external_prs.ingest key is absent" do
      config = parse("external_prs: {}\n")

      expect(config.external_prs.ingest.enabled).to be(false)
    end

    it "parses the Story 10 example config" do
      config = parse(<<~YAML)
        external_prs:
          ingest:
            enabled: true
            unknown: review_and_grade
            syrus_job_export: attach_or_create_job
            syrus_branch_export: create_epic
      YAML

      expect(config.external_prs.ingest.enabled).to be(true)
      expect(config.external_prs.ingest.unknown).to eq("review_and_grade")
      expect(config.external_prs.ingest.syrus_job_export).to eq("attach_or_create_job")
      expect(config.external_prs.ingest.syrus_branch_export).to eq("create_epic")
    end

    it "defaults the action-name fields when omitted but ingest is enabled" do
      config = parse("external_prs:\n  ingest:\n    enabled: true\n")

      expect(config.external_prs.ingest.unknown).to eq("review_and_grade")
      expect(config.external_prs.ingest.syrus_job_export).to eq("attach_or_create_job")
      expect(config.external_prs.ingest.syrus_branch_export).to eq("create_epic")
    end

    it "rejects a non-mapping external_prs value" do
      expect {
        parse("external_prs: true\n")
      }.to raise_error(SyrusYml::ParseError, /external_prs: must be a mapping/)
    end

    it "rejects a non-mapping external_prs.ingest value" do
      expect {
        parse("external_prs:\n  ingest: true\n")
      }.to raise_error(SyrusYml::ParseError, /external_prs\.ingest: must be a mapping/)
    end

    it "defaults bot_prs to repair, a 30-day refresh, and no drift limit" do
      bot_prs = parse("external_prs: {}\n").external_prs.bot_prs

      expect(bot_prs).to have_attributes(review_feedback: "repair", stale_action: "refresh", max_age_days: 30, max_commits_behind: nil)
      expect(bot_prs).to be_repair
    end

    it "parses an explicit bot_prs policy" do
      bot_prs = parse(<<~YAML).external_prs.bot_prs
        external_prs:
          bot_prs:
            review_feedback: wait
            stale_action: close
            max_age_days: 0
            max_commits_behind: 400
      YAML

      expect(bot_prs).to have_attributes(review_feedback: "wait", stale_action: "close", max_age_days: 0, max_commits_behind: 400)
      expect(bot_prs).not_to be_repair
    end

    it "rejects an unknown bot_prs action" do
      expect {
        parse("external_prs:\n  bot_prs:\n    stale_action: explode\n")
      }.to raise_error(SyrusYml::ParseError, /external_prs\.bot_prs\.stale_action: must be one of refresh, close, wait/)
      expect {
        parse("external_prs:\n  bot_prs:\n    max_age_days: soon\n")
      }.to raise_error(SyrusYml::ParseError, /external_prs\.bot_prs\.max_age_days: must be an integer/)
    end
  end

  describe "project: key" do
    it "returns nil when the project key is absent" do
      expect(parse("grade: []").project).to be_nil
    end

    it "parses id, label, kind, and path" do
      config = parse(<<~YAML)
        project:
          id: desktop
          label: Desktop App
          kind: desktop_app
          path: apps/desktop
      YAML

      expect(config.project).to eq(
        described_class::ProjectConfig.new(id: "desktop", label: "Desktop App", kind: "desktop_app", path: "apps/desktop")
      )
    end

    it "leaves every field nil when the project block is empty" do
      config = parse("project: {}\n")

      expect(config.project).to eq(described_class::ProjectConfig.new(id: nil, label: nil, kind: nil, path: nil))
    end

    it "rejects a non-mapping project value" do
      expect {
        parse("project: desktop\n")
      }.to raise_error(SyrusYml::ParseError, /project: must be a mapping/)
    end

    it "rejects a project id with invalid characters" do
      expect {
        parse("project:\n  id: \"desktop app\"\n")
      }.to raise_error(SyrusYml::ParseError, /project\.id: must match/)
    end

    it "rejects a project path with a leading slash" do
      expect {
        parse("project:\n  id: desktop\n  path: \"/desktop\"\n")
      }.to raise_error(SyrusYml::ParseError, /project\.path: must not start or end with \//)
    end

    it "rejects a project path with a trailing slash" do
      expect {
        parse("project:\n  id: desktop\n  path: \"desktop/\"\n")
      }.to raise_error(SyrusYml::ParseError, /project\.path: must not start or end with \//)
    end

    it "strips blank id/label/kind/path down to nil" do
      config = parse(<<~YAML)
        project:
          id: "   "
          label: "  "
          kind: ""
          path: "  "
      YAML

      expect(config.project).to eq(described_class::ProjectConfig.new(id: nil, label: nil, kind: nil, path: nil))
    end
  end

  describe "targets: key" do
    it "defaults to an empty target list when absent" do
      expect(parse("grade: []").targets).to eq([])
    end

    it "parses explicit targets and metadata" do
      config = parse(<<~YAML)
        targets:
          - name: renderer
            kind: library
            sources: ["src/**/*.ts"]
          - name: typecheck
            kind: grader
            run: npm run typecheck
            deps: [":renderer"]
            phases: [review, landing]
            required: true
            timeout_minutes: 20
      YAML

      expect(config.targets).to eq([
        described_class::TargetConfig.new(name: "renderer", kind: "library", command: nil, sources: [ "src/**/*.ts" ], deps: [], phases: [], required: false, timeout_minutes: nil, metadata: {}),
        described_class::TargetConfig.new(name: "typecheck", kind: "grader", command: "npm run typecheck", sources: [], deps: [ ":renderer" ], phases: %w[review landing], required: true, timeout_minutes: 20, metadata: {})
      ])
    end

    it "preserves CI check mapping metadata on explicit targets" do
      config = parse(<<~YAML)
        targets:
          - name: backend
            kind: repo_check
            run: bin/check-backend
            ci_checks: ["Backend CI", "backend / linux"]
      YAML

      expect(config.targets.first.metadata).to eq(
        "ci_checks" => [ "Backend CI", "backend / linux" ]
      )
    end

    it "rejects duplicate target names in one file" do
      expect {
        parse(<<~YAML)
          targets:
            - name: renderer
            - name: renderer
        YAML
      }.to raise_error(SyrusYml::ParseError, /targets\[1\]\.name.*duplicated/)
    end

    it "rejects unknown target kinds" do
      expect {
        parse("targets:\n  - name: renderer\n    kind: magical\n")
      }.to raise_error(SyrusYml::ParseError, /targets\[0\]\.kind/)
    end

    it "rejects dependency refs that are not labels" do
      expect {
        parse("targets:\n  - name: tests\n    deps: [renderer]\n")
      }.to raise_error(SyrusYml::ParseError, /targets\[0\]\.deps/)
    end

    it "rejects source scopes that escape the declaring directory" do
      expect {
        parse("targets:\n  - name: renderer\n    sources: [\"../shared/**/*.ts\"]\n")
      }.to raise_error(SyrusYml::ParseError, /targets\[0\]\.sources/)
    end

    it "rejects non-positive timeout metadata" do
      expect {
        parse("targets:\n  - name: tests\n    timeout_minutes: 0\n")
      }.to raise_error(SyrusYml::ParseError, /targets\[0\]\.timeout_minutes/)
    end
  end

  describe "target_graph.imports" do
    it "defaults to no imports when absent" do
      expect(parse("grade: []").target_graph.imports).to eq([])
    end

    it "parses explicit build-system graph imports" do
      config = parse(<<~YAML)
        target_graph:
          imports:
            - provider: bazel
              failures: warn
              config:
                query: //...
      YAML

      expect(config.target_graph.imports).to eq([
        described_class::TargetGraphImportConfig.new(
          provider: "bazel",
          failures: "warn",
          config: { "query" => "//..." }
        )
      ])
    end

    it "defaults imported graph failures to strict" do
      config = parse(<<~YAML)
        target_graph:
          imports:
            - provider: buck
      YAML

      expect(config.target_graph.imports.first.failures).to eq("strict")
    end

    it "rejects imports without a provider key" do
      expect {
        parse("target_graph:\n  imports:\n    - config: {}\n")
      }.to raise_error(SyrusYml::ParseError, /target_graph\.imports\[0\]\.provider/)
    end

    it "rejects unknown failure policies" do
      expect {
        parse("target_graph:\n  imports:\n    - provider: bazel\n      failures: maybe\n")
      }.to raise_error(SyrusYml::ParseError, /target_graph\.imports\[0\]\.failures/)
    end

    it "rejects non-mapping import config" do
      expect {
        parse("target_graph:\n  imports:\n    - provider: bazel\n      config: nope\n")
      }.to raise_error(SyrusYml::ParseError, /target_graph\.imports\[0\]\.config/)
    end
  end

  describe "merge_train" do
    it "parses the multisect failure rung" do
      config = parse(<<~YAML)
        merge_train:
          failure_rungs: [multisect]
      YAML

      expect(config.merge_train.failure_rungs).to eq([ "multisect" ])
    end

    it "ignores legacy multisect section width config" do
      config = parse(<<~YAML)
        merge_train:
          failure_rungs: [multisect]
          multisect:
            section_width: 1
      YAML

      expect(config.merge_train.failure_rungs).to eq([ "multisect" ])
    end

    it "rejects invalid failure rungs" do
      expect {
        parse(<<~YAML)
          merge_train:
            failure_rungs: [unknown]
        YAML
      }.to raise_error(SyrusYml::ParseError, /merge_train\.failure_rungs/)
    end
  end

  describe "deploy:" do
    it "keeps an untyped deploy exactly as written" do
      deploy = parse("deploy:\n  run: bin/deploy\n  mode: continuous\n").deploy

      expect(deploy.run).to eq("bin/deploy")
      expect(deploy.mode).to eq("continuous")
      expect([ deploy.type, deploy.plan ]).to eq([ nil, nil ])
    end

    it "requires run when no type is given" do
      expect { parse("deploy:\n  mode: manual\n") }.to raise_error(described_class::ParseError, /deploy.run: is required/)
    end

    context "with a plugin-provided type" do
      let(:yaml) do
        <<~YAML
          deploy:
            mode: continuous
            type: zealot_ios
            project: App/project.yml
            scheme: SoundFinder
            bundle_id_suffix: .alpha
        YAML
      end

      it "expands the type into the run script and carries the plan data" do
        deploy = parse(yaml).deploy

        expect(deploy.type).to eq("zealot_ios")
        expect(deploy.mode).to eq("continuous")
        expect(deploy.run).to eq(deploy.plan.script)
        expect(deploy.run).to include("xcodebuild archive", "BUNDLE_ID_SUFFIX=.alpha")
        expect(deploy.plan.capabilities).to eq("os" => "macos")
      end

      it "rejects run alongside type" do
        expect { parse("#{yaml}  run: bin/deploy\n") }.to raise_error(described_class::ParseError, /cannot be combined/)
      end

      it "reports provider validation errors against the type" do
        expect { parse(yaml.sub("scheme: SoundFinder", "scheme: ''")) }
          .to raise_error(described_class::ParseError, /deploy.type "zealot_ios": scheme is required/)
      end
    end

    it "rejects an unknown type" do
      expect { parse("deploy:\n  type: nope\n") }
        .to raise_error(described_class::ParseError, /unknown deploy type "nope"/)
    end
  end
end
