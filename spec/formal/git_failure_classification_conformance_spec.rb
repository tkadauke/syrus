require "rails_helper"

RSpec.describe "GitFailureClassification model conformance" do
  cases = FormalConformance.cases("git_failure_classification")
  let(:url) { "https://x-access-token:token@example.test/acme/widgets.git" }
  let(:git) { instance_double(GitRunner) }

  after { GitFailureDiagnosis.http_probe = nil }

  def capture(success:, status:, stdout: "")
    ProcessRunner::CaptureResult.new(
      result: instance_double(ProcessRunner::Result, success?: success, exit_status: status),
      stdout:, stderr: "", stdout_truncated: false, stderr_truncated: false
    )
  end

  it "covers every combination of the modeled inputs" do
    expect_input_coverage(cases, flags: %w[ref_present remote_ahead], command: %w[read push], exit: %w[one die],
      endpoint: %w[unreachable server_error denied other], listing: %w[reachable missing failed])
  end

  cases.each do |example|
    command, exit_name, ahead, listing, endpoint, ref_present = example.values_at(
      "command", "exit", "remote_ahead", "listing", "endpoint", "ref_present"
    )

    it "matches #{command} exit=#{exit_name} ahead=#{ahead} listing=#{listing} endpoint=#{endpoint} ref=#{ref_present}" do
      allow(git).to receive(:capture) do |*args, **_options|
        if args.first == "merge-base"
          capture(success: !ahead, status: ahead ? 1 : 0)
        elsif args.first == "ls-remote" && args.second != "--exit-code"
          capture(success: ahead, status: ahead ? 0 : 128, stdout: ahead ? "abc123\trefs/heads/main\n" : "")
        else
          case listing
          when "reachable" then capture(success: true, status: 0, stdout: "abc123\tHEAD\n")
          when "missing" then capture(success: false, status: 2)
          else capture(success: false, status: 128)
          end
        end
      end
      GitFailureDiagnosis.http_probe = lambda do |_url, headers:, userinfo:|
        expect(headers).to eq({})
        expect(userinfo).to eq([ "x-access-token", "token" ])
        { "unreachable" => :unreachable, "server_error" => 503, "denied" => 403, "other" => 200 }.fetch(endpoint)
      end

      args = if command == "push"
        [ "push", url, "HEAD:refs/heads/main" ]
      else
        [ "fetch", url, ref_present ? "refs/heads/main" : "*" ]
      end
      exit_status = exit_name == "die" ? 128 : 1
      diagnosis = GitFailureDiagnosis.call(git:, args:, exit_status:)
      error = GitRunner::GitError.new(args, exit_status, "", kind: diagnosis.kind)

      expect(diagnosis.kind&.to_s || "none").to eq(example.fetch("diagnosis"))
      expect(GitPushResult.classify(error).kind.to_s).to eq(example.fetch("push_outcome"))
    end
  end
end
