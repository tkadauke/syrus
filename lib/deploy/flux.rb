# frozen_string_literal: true

module Deploy
  # Flux reconciles the apps Kustomization from Git every ten minutes and
  # re-applies the manifest it finds there. That is exactly what you want
  # except during the few minutes when this script is replacing images, where
  # it would restore the previous image partway through the replacement.
  #
  # So: suspend the Kustomization, update its desired image overrides to this
  # revision, roll the live workloads, then resume. Updating the desired state
  # before the live state is what makes resuming a no-op instead of a second
  # rollout -- Flux comes back, compares, and finds the pod template it would
  # have written already running.
  #
  # The suspension is the dangerous part, because a suspension that is never
  # lifted stops a cluster reconciling indefinitely and nothing alerts on it.
  # An in-process cleanup handler is not enough: it does not run if the laptop
  # sleeps, the terminal closes, or the process is killed with -9. So suspend
  # also submits a server-side watchdog Job that resumes the Kustomization
  # after a TTL. On the normal path this script resumes first and the
  # watchdog's patch is a no-op; the watchdog is load-bearing only on the
  # paths where this script is no longer running.
  class Flux
    WATCHDOG_SERVICE_ACCOUNT = "syrus-deploy-watchdog"
    OWNER_ANNOTATION = "deploy.syrus.dev/flux-owner"
    CONVERGED_IMAGES_ANNOTATION = "deploy.syrus.dev/flux-converged-images"

    attr_reader :context

    def initialize(context)
      @context = context
      @suspended_by_deploy = false
      @image_snapshot = nil
      @ttl = nil
      @owner_token = "#{Time.now.to_i}-#{Process.pid}-#{object_id}"
    end

    def present?
      return @present if defined?(@present)

      @present = kubectl.exists?("kustomization", config.flux_kustomization)
    end

    # The watchdog TTL has to outlast every bounded phase that runs while Flux
    # is down, which is only knowable once the cluster's real rollout targets
    # are counted -- an environment running a subset of the workloads, or extra
    # plugin services, needs a different number.
    def configure_ttl!(rollout_target_count)
      budget = config.flux_suspend_budget_seconds(rollout_target_count)
      override = config.flux_suspend_ttl_override

      if override.nil?
        @ttl = budget
        return
      end

      @ttl = override
      return unless override < budget

      reporter.warn(
        "#{label}: FLUX_SUSPEND_TTL=#{override}s is below the computed deploy budget of " \
        "#{budget}s for #{rollout_target_count} rollout target(s)"
      )
    end

    def suspend!
      unless present?
        reporter.step("#{label}: flux kustomization '#{config.flux_kustomization}' not found in '#{config.flux_namespace}' — proceeding without suspend")
        return
      end

      if already_suspended?
        # Someone suspended this deliberately. Track the image overrides so a
        # failure can still restore them, but never resume what this deploy did
        # not suspend -- that would silently undo an operator's decision.
        reporter.step("#{label}: flux kustomization/#{config.flux_kustomization} was already suspended — leaving it suspended")
        return
      end

      ensure_watchdog_rbac!
      @converged_images = last_converged_images
      reporter.step("#{label}: suspending flux kustomization/#{config.flux_kustomization} (auto-resume in #{Duration.humanize(ttl)} if I crash)")
      claim = kubectl.patch(
        "kustomization", config.flux_kustomization,
        patch: { "metadata" => { "annotations" => { OWNER_ANNOTATION => @owner_token } },
                 "spec" => { "suspend" => true } },
        field_manager: config.flux_field_manager
      )
      raise "flux rejected the deploy claim: #{claim.stderr.strip}" unless claim.success?

      @suspended_by_deploy = true
      controls.push("flux kustomization/#{config.flux_kustomization} suspension") { resume! }
      schedule_watchdog!
    end

    # Snapshot first, then pin. An ordinary failure restores the snapshot
    # before Flux is resumed, so a failed deploy leaves the desired state
    # naming the revision that is actually running rather than the one that
    # did not finish rolling out.
    def pin_desired_images!(registries)
      return unless present?

      @image_snapshot = { "spec" => { "images" => last_converged_images } }
      controls.push("flux image overrides") { restore_desired_images! }

      reporter.step("#{label}: pinning flux image overrides to #{sha}")
      result = patch_images(desired_images(registries))
      raise "another deploy superseded this Flux rollout" unless result.success?
    end

    def resume!
      if @suspended_by_deploy && present?
        reporter.step("#{label}: resuming flux kustomization/#{config.flux_kustomization}")
        result = patch_suspend(false)
        raise "another deploy superseded this Flux rollout" unless result.success?

        request_reconcile!
        cancel_watchdog!
      end
      @suspended_by_deploy = false
      controls.discharge("flux kustomization/#{config.flux_kustomization} suspension")
    end

    def verify_desired_images!(registries)
      return if waiter.skip?
      return unless present?

      expected = registries.to_h { |name| [ name, sha ] }
      live = current_images.to_h { |image| [ image["name"], image["newTag"] ] }
      missing = expected.filter_map { |name, tag| "#{name}:#{tag}" unless live[name] == tag }
      return if missing.empty?

      raise Failure.new(
        "#{label}: flux image overrides do not include expected revision tags",
        detail: missing.join("\n")
      )
    end

    # The happy path's successful pin is the state we want to keep, so retire
    # the restore entry rather than let the stack undo a good deploy.
    def accept_desired_images!
      result = guarded_annotation(CONVERGED_IMAGES_ANNOTATION, JSON.generate(current_images))
      raise "another deploy superseded this Flux rollout" unless result.success?

      @image_snapshot = nil
      controls.discharge("flux image overrides")
    end

    # configure_ttl! always runs first; this is the floor if it ever does not.
    def ttl
      @ttl ||= config.flux_suspend_budget_seconds(config.rollout_targets.length)
    end

    private

    def restore_desired_images!
      snapshot = @image_snapshot
      raise ControlStack::Decline, "nothing was recorded to restore" if snapshot.nil?

      reporter.step("#{label}: restoring previous Flux image overrides")
      result = patch_images(Array(snapshot.dig("spec", "images")))
      raise ControlStack::Decline, "another deploy owns the Flux rollout" unless result.success?

      @image_snapshot = nil
    end

    def already_suspended?
      kubectl.jsonpath("kustomization", config.flux_kustomization, "{.spec.suspend}") == "true"
    end

    def current_images
      Array(kubectl.get_json("kustomization", config.flux_kustomization)&.dig("spec", "images"))
    end

    def last_converged_images
      encoded = kubectl.get_json("kustomization", config.flux_kustomization)
        &.dig("metadata", "annotations", CONVERGED_IMAGES_ANNOTATION)
      return current_images if encoded.nil? || encoded.empty?

      Array(JSON.parse(encoded))
    rescue JSON::ParserError
      current_images
    end

    # Plugin images are overridden too, or Flux would put a pinned plugin
    # workload back on whatever tag its source names. An override for an image
    # no resource uses is inert, so listing one that is not deployed costs
    # nothing.
    def desired_images(registries)
      wanted = registries.map { |name| { "name" => name, "newTag" => sha } }
      wanted_names = wanted.map { |image| image["name"] }
      current_images.reject { |image| wanted_names.include?(image["name"]) } + wanted
    end

    def patch_images(images)
      kubectl.patch(
        "kustomization", config.flux_kustomization,
        patch: guarded_patch("/spec/images", images), type: "json",
        field_manager: config.flux_image_field_manager
      )
    end

    def patch_suspend(value)
      patch = guarded_patch("/spec/suspend", value)
      patch << release_ownership_operation unless value
      kubectl.patch(
        "kustomization", config.flux_kustomization,
        patch: patch, type: "json", field_manager: config.flux_field_manager
      )
    end

    def guarded_annotation(name, value)
      path = "/metadata/annotations/#{name.gsub("~", "~0").gsub("/", "~1")}"
      kubectl.patch(
        "kustomization", config.flux_kustomization,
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

    def owner_annotation_path
      "/metadata/annotations/#{OWNER_ANNOTATION.gsub("~", "~0").gsub("/", "~1")}"
    end

    def release_ownership_operation
      {
        "op" => "replace", "path" => owner_annotation_path,
        "value" => "released-#{@owner_token}"
      }
    end

    def watchdog_patch
      guarded_patch("/spec/images", Array(@converged_images)) +
        [
          { "op" => "replace", "path" => "/spec/suspend", "value" => false },
          release_ownership_operation
        ]
    end

    def request_reconcile!
      kubectl.annotate(
        "kustomization", config.flux_kustomization,
        "reconcile.fluxcd.io/requestedAt=#{Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")}"
      )
    end

    # A ServiceAccount in the Flux namespace with get/patch on kustomizations,
    # and nothing else. Idempotent, and permanent: the cost is three objects
    # per cluster, against needing them to exist at the moment a deploy is
    # crashing.
    def ensure_watchdog_rbac!
      kubectl.apply(
        "apiVersion" => "v1",
        "kind" => "List",
        "items" => [
          {
            "apiVersion" => "v1", "kind" => "ServiceAccount",
            "metadata" => { "name" => WATCHDOG_SERVICE_ACCOUNT, "namespace" => config.flux_namespace }
          },
          {
            "apiVersion" => "rbac.authorization.k8s.io/v1", "kind" => "Role",
            "metadata" => { "name" => WATCHDOG_SERVICE_ACCOUNT, "namespace" => config.flux_namespace },
            "rules" => [
              {
                "apiGroups" => [ "kustomize.toolkit.fluxcd.io" ],
                "resources" => [ "kustomizations" ],
                "verbs" => %w[get patch]
              }
            ]
          },
          {
            "apiVersion" => "rbac.authorization.k8s.io/v1", "kind" => "RoleBinding",
            "metadata" => { "name" => WATCHDOG_SERVICE_ACCOUNT, "namespace" => config.flux_namespace },
            "subjects" => [
              {
                "kind" => "ServiceAccount",
                "name" => WATCHDOG_SERVICE_ACCOUNT,
                "namespace" => config.flux_namespace
              }
            ],
            "roleRef" => {
              "kind" => "Role",
              "name" => WATCHDOG_SERVICE_ACCOUNT,
              "apiGroup" => "rbac.authorization.k8s.io"
            }
          }
        ]
      )
    end

    # The watchdog sleeps out its whole TTL whatever happens. Left running
    # after a clean resume, it would fire inside the next deploy's suspension
    # and resume mid-rollout, so a deploy that resumed takes its own one down.
    def cancel_watchdog!
      return unless @watchdog_job

      kubectl.in_namespace(config.flux_namespace).delete("job", @watchdog_job)
      @watchdog_job = nil
    end

    def schedule_watchdog!
      @watchdog_job = "syrus-flux-resume-#{Time.now.to_i}-#{Process.pid}"
      kubectl.apply(
        "apiVersion" => "batch/v1",
        "kind" => "Job",
        "metadata" => {
          "name" => @watchdog_job,
          "namespace" => config.flux_namespace,
          "labels" => { "app" => WATCHDOG_SERVICE_ACCOUNT }
        },
        "spec" => {
          "ttlSecondsAfterFinished" => 60,
          "activeDeadlineSeconds" => ttl + 120,
          "backoffLimit" => 0,
          "template" => {
            "metadata" => { "labels" => { "app" => WATCHDOG_SERVICE_ACCOUNT } },
            "spec" => {
              "serviceAccountName" => WATCHDOG_SERVICE_ACCOUNT,
              "restartPolicy" => "Never",
              "securityContext" => {
                "runAsNonRoot" => true,
                "runAsUser" => 1001,
                "seccompProfile" => { "type" => "RuntimeDefault" }
              },
              "containers" => [
                {
                  "name" => "resume",
                  "image" => config.flux_watchdog_image,
                  "securityContext" => {
                    "allowPrivilegeEscalation" => false,
                    "capabilities" => { "drop" => [ "ALL" ] }
                  },
                  "command" => [ "/bin/sh", "-c" ],
                  "args" => [ watchdog_script ]
                }
              ]
            }
          }
        }
      )
    end

    def watchdog_script
      patch = JSON.generate(watchdog_patch)
      <<~SH
        sleep #{ttl}
        if kubectl -n #{config.flux_namespace} patch kustomization #{config.flux_kustomization} --field-manager #{config.flux_field_manager} --type json -p '#{patch}'; then
          echo "watchdog resumed kustomization/#{config.flux_kustomization}"
        else
          echo "watchdog ownership is stale; leaving kustomization/#{config.flux_kustomization} to its current deploy"
        fi
      SH
    end

    def kubectl = context.flux_kubectl
    def config = context.config
    def reporter = context.reporter
    def waiter = context.waiter
    def controls = context.controls
    def label = context.label
    def sha = context.sha
  end
end
