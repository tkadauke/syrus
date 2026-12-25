# frozen_string_literal: true

require "yaml"
require "json"
require "shellwords"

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
    OWNER_ANNOTATION = "deploy.syrus.dev/helm-release-owner"
    CONFIG_OWNER_ANNOTATION = "deploy.syrus.dev/helm-image-owner"
    CONVERGED_TAG_ANNOTATION = "deploy.syrus.dev/helm-release-converged-tag"

    attr_reader :context

    def initialize(context)
      @context = context
      @suspended_by_deploy = false
      @tag_snapshot = nil
      @ttl = nil
      @operator_suspended = false
      @owner_token = "#{Time.now.to_i}-#{Process.pid}-#{object_id}"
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

      if already_suspended? && !deploy_owned_suspension?
        @operator_suspended = true
        reporter.step("#{label}: helmrelease/#{name} was already suspended — leaving it suspended")
        return
      end

      @ttl = ttl
      ensure_watchdog_rbac!
      @tag_snapshot = last_converged_tag
      tag_claim = kubectl.patch(
        "configmap", configmap,
        patch: { "metadata" => { "annotations" => { CONFIG_OWNER_ANNOTATION => @owner_token } } }
      )
      raise "image tag ConfigMap rejected the deploy claim: #{tag_claim.stderr.strip}" unless tag_claim.success?

      schedule_watchdog!
      reporter.step("#{label}: suspending helmrelease/#{name} (auto-resume in #{Duration.humanize(ttl)} if I crash)")
      claim = kubectl.patch(
        "helmrelease", name,
        patch: {
          "metadata" => {
            "annotations" => {
              OWNER_ANNOTATION => @owner_token,
              CONVERGED_TAG_ANNOTATION => @tag_snapshot.to_s
            }
          },
          "spec" => { "suspend" => true }
        },
        field_manager: config.flux_field_manager
      )
      raise "helmrelease rejected the deploy claim: #{claim.stderr.strip}" unless claim.success?

      @suspended_by_deploy = true
      controls.push("helmrelease/#{name} suspension") { resume! }
    end

    def pin_image_tag!
      return unless present?

      @tag_snapshot ||= last_converged_tag
      controls.push("helmrelease image tag") { restore_image_tag! }
      reporter.step("#{label}: pinning helmrelease/#{name} image.tag to #{sha}")
      result = write_tag(sha)
      raise "another deploy superseded this HelmRelease rollout" unless result.success?
    end

    def resume!
      if @suspended_by_deploy && present?
        reporter.step("#{label}: resuming helmrelease/#{name}")
        result = patch_suspend(false)
        raise "another deploy superseded this HelmRelease rollout" unless result.success?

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
      return unless present?

      unless @operator_suspended
        result = guarded_annotation(CONVERGED_TAG_ANNOTATION, current_tag)
        raise "another deploy superseded this HelmRelease rollout" unless result.success?
      end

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
      raise ControlStack::Decline, "another deploy owns the HelmRelease rollout" unless result.success?

      @tag_snapshot = nil
    end

    # The tag is always written as a double-quoted scalar. Psych leaves a SHA
    # like 69948637e8 bare (Ruby's YAML only reads a float with a dot), but
    # Helm's YAML 1.2 parser reads it as 6.9948637e+15, so every workload got
    # an invalid image reference. A JSON string is a valid YAML quoted scalar.
    def image_values(tag) = "---\nimage:\n  tag: #{JSON.generate(tag.to_s)}\n"

    def write_tag(tag)
      if @operator_suspended
        return kubectl.apply(
          "apiVersion" => "v1", "kind" => "ConfigMap",
          "metadata" => { "name" => configmap, "namespace" => kubectl.namespace },
          "data" => { VALUES_KEY => image_values(tag) }
        )
      end

      kubectl.patch(
        "configmap", configmap,
        patch: config_guarded_patch("/data/#{escape_json_pointer(VALUES_KEY)}", image_values(tag)),
        type: "json"
      )
    end

    def already_suspended?
      kubectl.jsonpath("helmrelease", name, "{.spec.suspend}") == "true"
    end

    def current_owner
      kubectl.get_json("helmrelease", name)&.dig("metadata", "annotations", OWNER_ANNOTATION)
    end

    def deploy_owned_suspension?
      owner = current_owner.to_s
      !owner.empty? && !owner.start_with?("released-")
    end

    def last_converged_tag
      tag = kubectl.get_json("helmrelease", name)&.dig("metadata", "annotations", CONVERGED_TAG_ANNOTATION)
      tag.to_s.empty? ? current_tag : tag
    end

    def patch_suspend(value)
      patch = guarded_patch("/spec/suspend", value)
      patch << release_ownership_operation unless value
      kubectl.patch("helmrelease", name, patch: patch, type: "json", field_manager: config.flux_field_manager)
    end

    def guarded_annotation(annotation, value)
      path = "/metadata/annotations/#{escape_json_pointer(annotation)}"
      kubectl.patch(
        "helmrelease", name,
        patch: guarded_patch(path, value, operation: "add"), type: "json",
        field_manager: config.flux_field_manager
      )
    end

    def guarded_patch(path, value, operation: "replace")
      [
        { "op" => "test", "path" => owner_annotation_path, "value" => @owner_token },
        { "op" => operation, "path" => path, "value" => value }
      ]
    end

    def config_guarded_patch(path, value, operation: "replace")
      [
        { "op" => "test", "path" => config_owner_annotation_path, "value" => @owner_token },
        { "op" => operation, "path" => path, "value" => value }
      ]
    end

    def owner_annotation_path = "/metadata/annotations/#{escape_json_pointer(OWNER_ANNOTATION)}"
    def config_owner_annotation_path = "/metadata/annotations/#{escape_json_pointer(CONFIG_OWNER_ANNOTATION)}"
    def escape_json_pointer(value) = value.gsub("~", "~0").gsub("/", "~1")

    def release_ownership_operation
      { "op" => "replace", "path" => owner_annotation_path, "value" => "released-#{@owner_token}" }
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
              { "apiGroups" => [ "helm.toolkit.fluxcd.io" ], "resources" => [ "helmreleases" ], "verbs" => %w[get patch] },
              { "apiGroups" => [ "" ], "resources" => [ "configmaps" ], "verbs" => %w[get patch] }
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

    def watchdog_tag_patch = config_guarded_patch(
      "/data/#{escape_json_pointer(VALUES_KEY)}",
      image_values(@tag_snapshot)
    )

    def watchdog_resume_patch
      guarded_patch("/spec/suspend", false) + [ release_ownership_operation ]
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
      result = kubectl.apply(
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
                    sleep #{Shellwords.escape(@ttl.to_s)}
                    if kubectl -n #{Shellwords.escape(kubectl.namespace)} patch configmap #{Shellwords.escape(configmap)} --type json -p #{Shellwords.escape(JSON.generate(watchdog_tag_patch))} && \
                       kubectl -n #{Shellwords.escape(kubectl.namespace)} patch helmrelease #{Shellwords.escape(name)} --field-manager #{Shellwords.escape(config.flux_field_manager)} --type json -p #{Shellwords.escape(JSON.generate(watchdog_resume_patch))}; then
                      echo "watchdog restored and resumed its HelmRelease"
                    else
                      echo "watchdog ownership is stale; leaving the HelmRelease to its current deploy"
                    fi
                  SH
                }
              ]
            }
          }
        }
      )
      raise "could not install HelmRelease watchdog: #{result.stderr.strip}" unless result.success?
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
