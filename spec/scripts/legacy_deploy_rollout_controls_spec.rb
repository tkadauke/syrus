require "spec_helper"
require "open3"

RSpec.describe "bin/deploy-legacy rollout controls" do
  let(:root) { File.expand_path("../..", __dir__) }
  let(:deploy) { File.read(File.join(root, "bin/deploy-legacy")) }

  def helper(name)
    deploy[/^#{Regexp.escape(name)}\(\) \{.*?^\}/m] or raise "missing #{name}"
  end

  def bash(script, env = {})
    Open3.capture3(env, "bash", "-c", script, chdir: root)
  end

  it "parses plain and compound durations and rejects malformed values" do
    function = helper("duration_to_seconds")
    out, err, status = bash(<<~SH)
      set -euo pipefail
      #{function}
      duration_to_seconds 90
      duration_to_seconds 1m30s
      duration_to_seconds 1h30m
      ! duration_to_seconds 1h30x
    SH

    expect(status).to be_success, err
    expect(out.lines.map(&:chomp)).to eq(%w[90 90 5400])
    expect(err).to include("invalid duration '1h30x'")
  end

  it "paces immediately failing rollout status calls" do
    out, err, status = bash(<<~SH)
      set -euo pipefail
      ROLLOUT_TIMEOUT=2s
      ROLLOUT_STALL_DIAGNOSE_INTERVAL=1s
      ROLLOUT_MIN_POLL_INTERVAL=1s
      ROLLOUT_VERBOSE_DIAGNOSTICS=false
      # Unsetting Bash’s special variable lets the fake sleep advance time.
      unset SECONDS
      SECONDS=0
      dry_run_skips_wait() { return 1; }
      sleep() { SECONDS=$((SECONDS + $1)); }
      #{helper("duration_to_seconds")}
      diagnose_rollout_target_full() { :; }
      kubectl() {
        echo "$SECONDS" >&3
        if [ "${last_poll:-}" = "$SECONDS" ]; then exit 99; fi
        last_poll=$SECONDS
        return 1
      }
      exec 3>&1
      #{helper("wait_for_rollout_target")}
      wait_for_rollout_target staging kubeconfig namespace deployment/app
    SH

    expect(status).not_to be_success
    polls = out.lines.map { |line| Integer(line) }
    expect(polls.first).to eq(0)
    expect(polls.last).to eq(2)
    polls.each_cons(2) { |earlier, later| expect(later - earlier).to be >= 1 }
    expect(err).to include("still not rolled out after 2s")
  end

  it "fails fast when Kubernetes reports the progress deadline was exceeded" do
    out, err, status = bash(<<~SH)
      set -euo pipefail
      ROLLOUT_TIMEOUT=30s
      ROLLOUT_STALL_DIAGNOSE_INTERVAL=10s
      ROLLOUT_MIN_POLL_INTERVAL=1s
      ROLLOUT_VERBOSE_DIAGNOSTICS=false
      #{helper("duration_to_seconds")}
      diagnose_rollout_target_full() { :; }
      dry_run_skips_wait() { return 1; }
      sleep() { exit 99; }
      kubectl() { echo 'error: deployment exceeded its progress deadline'; return 1; }
      #{helper("wait_for_rollout_target")}
      wait_for_rollout_target staging kubeconfig namespace deployment/app
    SH

    expect(status).not_to be_success
    expect(out).to be_empty
    expect(err).to include("error: deployment exceeded its progress deadline", "staging: deployment/app exceeded its progress deadline")
    expect(err).not_to include("still rolling out")
  end

  it "leaves an operator-suspended backup CronJob suspended" do
    out, err, status = bash(<<~SH)
      set -euo pipefail
      MYSQL_BACKUP_CRONJOB=syrus-mysql-backup
      ACTIVE_BACKUP_KUBECONFIG=
      ACTIVE_BACKUP_NAMESPACE=
      ACTIVE_BACKUP_LABEL=
      ACTIVE_BACKUP_SUSPENDED_BY_DEPLOY=false
      kubectl() {
        case " $* " in
          *" -o jsonpath="*) echo true ;;
          *" patch "*) echo PATCHED ;;
        esac
      }
      drain_mysql_backup_pods() { :; }
      #{helper("suspend_mysql_backup")}
      #{helper("resume_mysql_backup")}
      suspend_mysql_backup kubeconfig namespace staging
      resume_mysql_backup kubeconfig namespace staging
    SH

    expect(status).to be_success, err
    expect(out).to include("was already suspended")
    expect(out).not_to include("PATCHED")
  end

  it "verifies live confined admission when a worker requires it" do
    out, err, status = bash(<<~SH)
      set -euo pipefail
      WORKER_WORKLOADS=(deployment/syrus-worker-home)
      kubectl() {
        case " $* " in
          *" get "*) return 0 ;;
          *" printenv SYRUS_VERIFY_COWORKER_CONFINEMENT "*) echo true ;;
          *" bin/rails runner "*) echo '{"runtime_verified":true,"live_admission":true,"broker_authorized":true}' ;;
        esac
      }
      #{helper("verify_coworker_confinement")}
      verify_coworker_confinement production kubeconfig namespace
    SH

    expect(status).to be_success, err
    expect(out).to include("verified coworker confinement admission check")
    expect(out).to include('"broker_authorized":true')
  end

  it "does not schedule a watchdog or resume operator-suspended Flux" do
    out, err, status = bash(<<~SH)
      set -euo pipefail
      FLUX_NAMESPACE=flux-system
      FLUX_KUSTOMIZATION=apps
      FLUX_SUSPEND_TTL=1200
      ACTIVE_FLUX_KUBECONFIG=
      ACTIVE_FLUX_LABEL=
      ACTIVE_FLUX_SUSPENDED_BY_DEPLOY=false
      flux_kustomization_exists() { return 0; }
      kubectl() { echo true; }
      ensure_watchdog_rbac() { echo RBAC; }
      schedule_resume_watchdog() { echo WATCHDOG; }
      flux_request_reconcile() { echo RECONCILE; }
      #{helper("flux_suspend_with_watchdog")}
      #{helper("flux_resume_now")}
      flux_suspend_with_watchdog kubeconfig staging
      flux_resume_now kubeconfig staging
    SH

    expect(status).to be_success, err
    expect(out).to include("was already suspended")
    expect(out).not_to include("RBAC")
    expect(out).not_to include("WATCHDOG")
    expect(out).not_to include("RECONCILE")
  end

  it "restores image overrides without resuming operator-suspended Flux" do
    out, err, status = bash(<<~SH)
      set -euo pipefail
      SHA=new-sha
      REGISTRY=ghcr.io/example/syrus
      WORKER_DEV_REGISTRY=ghcr.io/example/syrus-worker-dev
      PLUGIN_REGISTRIES=()
      FLUX_NAMESPACE=flux-system
      FLUX_KUSTOMIZATION=apps
      FLUX_SUSPEND_TTL=1200
      FLUX_IMAGE_FIELD_MANAGER=flux-client-side-apply
      ACTIVE_FLUX_KUBECONFIG=
      ACTIVE_FLUX_LABEL=
      ACTIVE_FLUX_IMAGES_SNAPSHOT=
      ACTIVE_FLUX_SUSPENDED_BY_DEPLOY=false
      ACTIVE_BACKUP_KUBECONFIG=
      ACTIVE_PREPULL_KUBECONFIG=
      ACTIVE_DB_PREPARE_KUBECONFIG=
      kubectl() {
        case " $* " in
          *" -o jsonpath="*) echo true ;;
          *" -o json "*) echo '{"spec":{"images":[{"name":"ghcr.io/example/syrus","newTag":"old-sha"}]}}' ;;
          *" patch "*) echo "PATCH $*" >&2 ;;
        esac
      }
      flux_kustomization_exists() { return 0; }
      ensure_watchdog_rbac() { echo RBAC; }
      schedule_resume_watchdog() { echo WATCHDOG; }
      flux_request_reconcile() { echo RECONCILE; }
      #{helper("flux_suspend_with_watchdog")}
      #{helper("flux_resume_now")}
      #{helper("flux_desired_images_snapshot_patch")}
      #{helper("flux_desired_images_patch")}
      #{helper("flux_pin_desired_images")}
      #{helper("flux_restore_desired_images")}
      #{helper("cleanup_rollout_controls")}
      flux_suspend_with_watchdog kubeconfig staging
      flux_pin_desired_images kubeconfig staging
      cleanup_rollout_controls
    SH

    expect(status).to be_success, err
    expect(err).to include("old-sha")
    expect(err).not_to include('{"spec":{"suspend":false}}')
    expect(out).not_to include("WATCHDOG")
    expect(out).not_to include("RECONCILE")
  end
end
