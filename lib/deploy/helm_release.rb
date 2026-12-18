# frozen_string_literal: true

require "yaml"

module Deploy
  # The Flux HelmRelease that installs the Syrus chart, where one does.
  #
  # helm-controller upgrades the release whenever its chart or values change,
  # and an upgrade writes every workload's image from `image.tag`. Left alone
  # during a deploy, a chart release landing on main -- often in the very
  # commit being deployed -- would upgrade with the previous tag and put pods
  # back on the old revision mid-rollout. So, like the apps Kustomization, the
  # release is suspended while images change and resumed after.
  #
  # `image.tag` lives in a ConfigMap only the deploy writes
  # (`valuesFrom`, after the environment's values). It is updated while the
  # release is suspended, so resuming finds the tag that is already running and
  # the upgrade changes no pod. A failure restores the previous tag first.
  # Nothing about a deploy needs a commit to the infrastructure repository.
  #
  # Without a HelmRelease (staging, or any cluster still on plain manifests)
  # every step is a no-op.
  class HelmRelease
    WATCHDOG_SERVICE_ACCOUNT = "syrus-deploy-watchdog"
    VALUES_KEY = "values.yaml"

    attr_reader :context

    def initialize(context)
      @context = context
      @suspended_by_deploy = false
      @tag_snapshot = nil
      @ttl = nil
    end

    def present?
      return @present if defined?(@present)

      @present = kubectl.exists?("helmrelease", name)
    end

    def suspend!(ttl:)
      unless present?
        reporter.step("#{label}: no helmrelease/#{name} in '#{kubectl.namespace}' — workloads are not Helm-managed")
        return
      end

      if already_suspended?
        reporter.step("#{label}: helmrelease/#{name} was already suspended — leaving it suspended")
        return
      end

      @ttl = ttl
      ensure_watchdog_rbac!
      reporter.step("#{label}: suspending helmrelease/#{name} (auto-resume in #{Duration.humanize(ttl)} if I crash)")
      patch_suspend(true)
      @suspended_by_deploy = true
      controls.push("helmrelease/#{name} suspension") { resume! }
      schedule_watchdog!
    end

    def pin_image_tag!
      return unless present?

      @tag_snapshot = current_tag
      controls.push("helmrelease image tag") { restore_image_tag! }
      reporter.step("#{label}: pinning helmrelease/#{name} image.tag to #{sha}")
      write_tag(sha)
    end

    def resume!
      if @suspended_by_deploy && present?
        reporter.step("#{label}: resuming helmrelease/#{name}")
        patch_suspend(false)
        kubectl.annotate(
          "helmrelease", name,
          "reconcile.fluxcd.io/requestedAt=#{Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")}"
        )
        cancel_watchdog!
      end
      @suspended_by_deploy = false
      controls.discharge("helmrelease/#{name} suspension")
    end

    def verify_image_tag!
      return if waiter.skip?
      return unless present?
      return if current_tag == sha

      raise Failure.new(
        "#{label}: helmrelease/#{name} image.tag is #{current_tag.inspect}, expected #{sha}",
        detail: "configmap/#{configmap}"
      )
    end

    def accept_image_tag!
      @tag_snapshot = nil
      controls.discharge("helmrelease image tag")
    end

    def current_tag
      text = kubectl.get_json("configmap", configmap)&.dig("data", VALUES_KEY).to_s
      YAML.safe_load(text)&.dig("image", "tag")&.to_s
    rescue Psych::Exception
      nil
    end

    private

    def restore_image_tag!
      previous = @tag_snapshot
      raise ControlStack::Decline, "no previous image.tag was recorded" if previous.nil?

      reporter.step("#{label}: restoring helmrelease/#{name} image.tag to #{previous}")
      result = write_tag(previous)
      raise "the restore was rejected: #{result.stderr.strip}" unless result.success?

      @tag_snapshot = nil
    end

    def write_tag(tag)
      kubectl.apply(
        "apiVersion" => "v1", "kind" => "ConfigMap",
        "metadata" => { "name" => configmap, "namespace" => kubectl.namespace },
        "data" => { VALUES_KEY => YAML.dump("image" => { "tag" => tag.to_s }) }
      )
    end

    def already_suspended?
      kubectl.jsonpath("helmrelease", name, "{.spec.suspend}") == "true"
    end

    def patch_suspend(value)
      kubectl.patch("helmrelease", name, patch: { "spec" => { "suspend" => value } })
    end

    def ensure_watchdog_rbac!
      kubectl.apply(
        "apiVersion" => "v1",
        "kind" => "List",
        "items" => [
          {
            "apiVersion" => "v1", "kind" => "ServiceAccount",
            "metadata" => { "name" => WATCHDOG_SERVICE_ACCOUNT, "namespace" => kubectl.namespace }
          },
          {
            "apiVersion" => "rbac.authorization.k8s.io/v1", "kind" => "Role",
            "metadata" => { "name" => WATCHDOG_SERVICE_ACCOUNT, "namespace" => kubectl.namespace },
            "rules" => [
              { "apiGroups" => [ "helm.toolkit.fluxcd.io" ], "resources" => [ "helmreleases" ], "verbs" => %w[get patch] }
            ]
          },
          {
            "apiVersion" => "rbac.authorization.k8s.io/v1", "kind" => "RoleBinding",
            "metadata" => { "name" => WATCHDOG_SERVICE_ACCOUNT, "namespace" => kubectl.namespace },
            "subjects" => [
              { "kind" => "ServiceAccount", "name" => WATCHDOG_SERVICE_ACCOUNT, "namespace" => kubectl.namespace }
            ],
            "roleRef" => { "kind" => "Role", "name" => WATCHDOG_SERVICE_ACCOUNT, "apiGroup" => "rbac.authorization.k8s.io" }
          }
        ]
      )
    end

    # The watchdog sleeps out its whole TTL whatever happens. Left running
    # after a clean resume, it would fire inside the next deploy's suspension
    # and resume mid-rollout, so a deploy that resumed takes its own one down.
    def cancel_watchdog!
      return unless @watchdog_job

      kubectl.delete("job", @watchdog_job)
      @watchdog_job = nil
    end

    def schedule_watchdog!
      @watchdog_job = "syrus-helmrelease-resume-#{Time.now.to_i}-#{Process.pid}"
      kubectl.apply(
        "apiVersion" => "batch/v1",
        "kind" => "Job",
        "metadata" => {
          "name" => @watchdog_job,
          "namespace" => kubectl.namespace,
          "labels" => { "app" => WATCHDOG_SERVICE_ACCOUNT }
        },
        "spec" => {
          "ttlSecondsAfterFinished" => 60,
          "activeDeadlineSeconds" => @ttl + 120,
          "backoffLimit" => 0,
          "template" => {
            "metadata" => { "labels" => { "app" => WATCHDOG_SERVICE_ACCOUNT } },
            "spec" => {
              "serviceAccountName" => WATCHDOG_SERVICE_ACCOUNT,
              "restartPolicy" => "Never",
              "securityContext" => {
                "runAsNonRoot" => true, "runAsUser" => 1001, "seccompProfile" => { "type" => "RuntimeDefault" }
              },
              "containers" => [
                {
                  "name" => "resume",
                  "image" => config.flux_watchdog_image,
                  "securityContext" => { "allowPrivilegeEscalation" => false, "capabilities" => { "drop" => [ "ALL" ] } },
                  "command" => [ "/bin/sh", "-c" ],
                  "args" => [ <<~SH ]
                    sleep #{@ttl}
                    kubectl -n #{kubectl.namespace} patch helmrelease #{name} --type merge -p '{"spec":{"suspend":false}}'
                    echo "watchdog resumed helmrelease/#{name}"
                  SH
                }
              ]
            }
          }
        }
      )
    end

    def name = config.helm_release
    def configmap = config.helm_image_values_configmap
    def kubectl = context.kubectl
    def config = context.config
    def reporter = context.reporter
    def waiter = context.waiter
    def controls = context.controls
    def label = context.label
    def sha = context.sha
  end
end
