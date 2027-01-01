# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "open3"
require "tmpdir"
require_relative "../../lib/deploy/helm_chart_equivalence"

# The Helm chart at deploy/helm/syrus, and the check that proves it renders
# what production runs. Three layers, from always-on to environment-gated:
#
#   - the comparison's own rules, on fixtures (no tools needed);
#   - rendering the chart (needs helm; skipped cleanly without it);
#   - equivalence with the infrastructure repository's rendered production
#     manifests (needs that checkout and its environment values; skipped
#     cleanly otherwise, so CI without them stays green).
RSpec.describe Deploy::HelmChartEquivalence do
  def yaml(*docs) = docs.map { |d| YAML.dump(d) }.join

  def deployment(name, labels: { "app" => "syrus" }, image: "ghcr.io/tkadauke/syrus", env: [])
    {
      "apiVersion" => "apps/v1", "kind" => "Deployment",
      "metadata" => { "name" => name, "labels" => labels },
      "spec" => { "template" => { "spec" => { "containers" => [ { "name" => "c", "image" => image, "env" => env } ] } } }
    }
  end

  def compare(reference, rendered, tag: "abc1234567")
    described_class.new(reference: [ reference ], rendered: rendered, tag: tag).compare
  end

  describe "documented differences" do
    it "treats the reference's Flux-tagged images, inline Rails keys and Helm metadata as equal to the chart's" do
      reference = yaml(
        deployment("syrus-web", env: [ { "name" => "RAILS_MASTER_KEY", "value" => "literal" }, { "name" => "TZ", "value" => "UTC" } ]),
        { "apiVersion" => "v1", "kind" => "Secret", "metadata" => { "name" => "syrus-minio" } },
        { "apiVersion" => "batch/v1", "kind" => "CronJob", "metadata" => { "name" => "syrus-mysql-backup" } },
        { "apiVersion" => "v1", "kind" => "PersistentVolumeClaim", "metadata" => { "name" => "syrus-search", "labels" => { "app" => "syrus" } } },
        { "apiVersion" => "v1", "kind" => "Service", "metadata" => { "name" => "unlabelled" } },
      )
      helm = { "app.kubernetes.io/managed-by" => "Helm", "helm.sh/chart" => "syrus-0.1.1" }
      rendered = yaml(
        deployment("syrus-web", labels: { "app" => "syrus" }.merge(helm), image: "ghcr.io/tkadauke/syrus:abc1234567", env: [
          { "name" => "RAILS_MASTER_KEY", "valueFrom" => { "secretKeyRef" => { "key" => "master_key", "name" => "syrus-rails" } } },
          { "name" => "TZ", "value" => "UTC" }
        ]),
        { "apiVersion" => "v1", "kind" => "PersistentVolumeClaim",
          "metadata" => { "name" => "syrus-search", "labels" => { "app" => "syrus" }.merge(helm),
                          "annotations" => { "helm.sh/resource-policy" => "keep" } } },
        { "apiVersion" => "v1", "kind" => "Service", "metadata" => { "name" => "unlabelled", "labels" => { "app" => "syrus" }.merge(helm) } },
      )

      result = compare(reference, rendered)

      expect(result.report).to eq("")
      expect(result).to be_identical
    end

    it "ignores the adoption metadata the cutover adds to the reference, and nothing else" do
      adopted = deployment("syrus-web", labels: { "app" => "syrus", "app.kubernetes.io/managed-by" => "Helm" })
      adopted["metadata"]["annotations"] = {
        "meta.helm.sh/release-name" => "syrus", "meta.helm.sh/release-namespace" => "syrus-production",
        "kustomize.toolkit.fluxcd.io/prune" => "disabled", "team" => "core"
      }
      rendered = deployment("syrus-web", labels: { "app" => "syrus", "app.kubernetes.io/managed-by" => "Helm" },
        image: "ghcr.io/tkadauke/syrus:abc1234567")

      result = compare(yaml(adopted), yaml(rendered))

      expect(result.report).to include("metadata.annotations")
      rendered["metadata"]["annotations"] = { "team" => "core" }
      expect(compare(yaml(adopted), yaml(rendered))).to be_identical
    end

    it "leaves images outside Syrus's repositories exactly as the reference pins them" do
      result = compare(yaml(deployment("syrus-mysql", image: "mysql:8.0.45")), yaml(deployment("syrus-mysql", image: "mysql:8.0.46")))

      expect(result.report).to include("image: reference \"mysql:8.0.45\", chart \"mysql:8.0.46\"")
    end
  end

  describe "what it reports" do
    it "names a changed field by its path, with list items named" do
      reference = yaml(deployment("syrus-web", env: [ { "name" => "TZ", "value" => "UTC" } ]))
      rendered = yaml(deployment("syrus-web", env: [ { "name" => "TZ", "value" => "America/New_York" } ]))

      expect(compare(reference, rendered).report)
        .to include('spec.template.spec.containers[c].env[TZ].value: reference "UTC", chart "America/New_York"')
    end

    it "is order-sensitive for lists, since env and args order matter to a pod" do
      a = { "name" => "A", "value" => "1" }
      b = { "name" => "B", "value" => "2" }

      expect(compare(yaml(deployment("w", env: [ a, b ])), yaml(deployment("w", env: [ b, a ])))).not_to be_identical
    end

    it "names the first differing line of an embedded script" do
      script = ->(grant) { { "name" => "SCRIPT", "value" => "#!/bin/sh\nset -e\n#{grant}\n" } }
      result = compare(yaml(deployment("w", env: [ script.call("GRANT A;") ])), yaml(deployment("w", env: [ script.call("GRANT B;") ])))

      expect(result.report).to include('differs from line 3: reference "GRANT A;", chart "GRANT B;"')
    end

    it "lists objects only one side has" do
      result = compare(yaml(deployment("gone")), yaml(deployment("new")))

      expect(result.missing).to eq([ "Deployment/gone" ])
      expect(result.extra).to eq([ "Deployment/new" ])
    end
  end

  describe ".schema_file_for" do
    it "names kubeconform's standalone schema files and skips custom resources" do
      expect(described_class.schema_file_for("apps/v1", "Deployment")).to eq("deployment-apps-v1.json")
      expect(described_class.schema_file_for("batch/v1", "CronJob")).to eq("cronjob-batch-v1.json")
      expect(described_class.schema_file_for("v1", "PersistentVolumeClaim")).to eq("persistentvolumeclaim-v1.json")
      expect(described_class.schema_file_for("traefik.containo.us/v1alpha1", "IngressRoute")).to be_nil
    end
  end

  describe ".kubeconform_command" do
    it "validates offline against the baked schemas when the directory exists" do
      Dir.mktmpdir do |dir|
        stub_const("ENV", ENV.to_h.merge("SYRUS_KUBECONFORM_SCHEMA_DIR" => dir))

        expect(described_class.kubeconform_command).to include("-schema-location", File.join(dir, described_class::SCHEMA_FILE_TEMPLATE))
      end
    end

    it "falls back to kubeconform's default catalog without baked schemas" do
      stub_const("ENV", ENV.to_h.merge("SYRUS_KUBECONFORM_SCHEMA_DIR" => "/nonexistent/kubeconform-schemas"))

      expect(described_class.kubeconform_command).not_to include("-schema-location")
    end
  end

  describe "rendering the chart" do
    before { skip "helm is not installed" unless described_class.helm_available? }

    let(:example) { described_class::EXAMPLE_VALUES }

    def render(*overrides, values: [ example ])
      args = [ "helm", "template", "syrus", described_class::CHART, "--namespace", "syrus-test" ]
      values.each { |file| args.push("-f", file) }
      overrides.each { |o| args.push("--set", o) }
      out, err, status = Open3.capture3(*args)
      [ status.success? ? YAML.load_stream(out).compact : nil, err ]
    end

    describe "Prometheus rules" do
      def prometheus_rule(*overrides)
        docs, err = render("prometheusRules.enabled=true", *overrides)
        expect(docs).not_to be_nil, err
        resource = docs.find { |doc| doc["kind"] == "PrometheusRule" }
        expect(resource).not_to be_nil, "Expected the enabled chart to ship Syrus alerts"
        resource
      end

      it "requires no Prometheus Operator by default or when explicitly disabled" do
        [ [], [ "prometheusRules.enabled=false" ] ].each do |args|
          docs, err = render(*args)
          expect(docs).not_to be_nil, err
          expect(docs).not_to include(a_hash_including("kind" => "PrometheusRule"))
        end
      end

      it "ships valid alert groups and links each alert to its default-branch runbook" do
        resource = prometheus_rule
        expect(resource["apiVersion"]).to eq("monitoring.coreos.com/v1")
        spec = resource.fetch("spec")
        groups = spec.fetch("groups")
        expect(groups).to all(include("name" => a_string_matching(/\S/)))
        rules = groups.flat_map { |group| group.fetch("rules") }
        expected = {
          "SyrusInvariantViolated" => "syrus-invariant-violated.md",
          "SyrusInvariantViolatedCritical" => "syrus-invariant-violated.md",
          "SyrusControlPlaneQueueStale" => "syrus-control-plane-queue-stale.md",
          "SyrusNoLandings" => "syrus-no-landings.md",
          "SyrusRecurringJobStale" => "syrus-recurring-job-stale.md",
          "SyrusMetricsAbsent" => "syrus-metrics-absent.md"
        }
        directory = "docs/engineering/operations/runbooks"
        expect(rules.map { |rule| rule.fetch("alert") }).to match_array(expected.keys)
        rules.each do |rule|
          name = rule.fetch("alert")
          expect(rule.fetch("expr")).to be_a(String).and match(/\S/)
          runbook = File.read(File.expand_path("../../#{directory}/#{expected.fetch(name)}", __dir__))
          rule.fetch("expr").scan(/\bsyrus_\w+/).uniq.each do |metric|
            expect(runbook).to include(metric), "#{name} runbook omits triggering metric #{metric}"
          end
          critical = %w[SyrusInvariantViolatedCritical SyrusControlPlaneQueueStale SyrusMetricsAbsent].include?(name)
          expect(rule.fetch("for")).to eq(critical ? "15m" : "30m")
          expect(rule.dig("labels", "severity")).to eq(critical ? "critical" : "warning")
          expect(rule.fetch("annotations")).to include(
            "summary" => a_string_matching(/\S/), "description" => a_string_matching(/\S/),
            "runbook_url" => "https://github.com/tkadauke/syrus/blob/main/#{directory}/#{expected.fetch(name)}"
          )
        end
        expect(expected.values.uniq).to match_array(Dir.glob("**/*.md", base: File.expand_path("../../#{directory}", __dir__)))

        if system("promtool", "--version", out: File::NULL, err: File::NULL)
          Dir.mktmpdir do |dir|
            path = File.join(dir, "rules.yaml")
            File.write(path, YAML.dump(spec))
            output, status = Open3.capture2e("promtool", "check", "rules", path)
            expect(status).to be_success, output

            fixture = File.expand_path("../fixtures/prometheus/helm-alerts.yaml", __dir__)
            FileUtils.cp(fixture, dir)
            output, status = Open3.capture2e("promtool", "test", "rules", File.basename(fixture), chdir: dir)
            expect(status).to be_success, output
          end
        end
      end

      it "honors the operator selector and custom runbook directory" do
        resource = prometheus_rule("prometheusRules.labels.release=monitoring",
          "prometheusRules.runbookBaseUrl=https://example.org/books/")
        expect(resource.dig("metadata", "labels")).to include("release" => "monitoring")
        resource.dig("spec", "groups").each do |group|
          group.fetch("rules").each do |rule|
            expect(rule.dig("annotations", "runbook_url")).to match(%r{\Ahttps://example.org/books/[^/]+\.md\z})
          end
        end
      end

      it "keeps the chart's recurring intervals aligned with class-backed production tasks" do
        require "fugit"

        tasks = YAML.load_file(File.expand_path("../../config/recurring.yml", __dir__), aliases: true).fetch("production")
        intervals = tasks.select { |_, task| task["class"] }.transform_values do |task|
          Fugit.parse(task.fetch("schedule")).rough_frequency
        end
        groups = YAML.load_file(File.join(described_class::CHART, "files/recurring.yaml"))
        actual = groups.flat_map do |group|
          group.fetch("tasks").map { |task| [ task, group.fetch("seconds") ] }
        end
        expect(actual).to match_array(intervals.to_a)
      end
    end

    def objects(docs) = docs.map { |d| "#{d['kind']}/#{d.dig('metadata', 'name')}" }.sort

    def worker_workloads(docs)
      pools = YAML.safe_load_file(example).dig("workers", "compute", "pools")
      expected = [ "syrus-worker-home", *pools.map { |pool| "syrus-worker-#{pool.fetch("name")}" } ]
      workers = docs.select do |doc|
        %w[Deployment DaemonSet].include?(doc["kind"]) && doc.dig("metadata", "name").start_with?("syrus-worker-")
      end
      expect(workers.map { |worker| worker.dig("metadata", "name") }).to include(*expected)
      workers
    end

    it "lints cleanly with the production-shaped example values" do
      out, status = Open3.capture2e("helm", "lint", described_class::CHART, "-f", example)

      expect(status).to be_success, out
    end

    it "renders every production workload, service, volume and route" do
      docs, err = render

      expect(docs).not_to be_nil, err
      expect(objects(docs)).to eq(objects(docs).uniq)
      expect(objects(docs)).to include(*%w[
        CronJob/syrus-mysql-slow-log-rotate
        DaemonSet/syrus-worker-compute DaemonSet/syrus-worker-compute-large
        Deployment/syrus-git-mirror Deployment/syrus-mysql Deployment/syrus-preview
        Deployment/syrus-web Deployment/syrus-worker-home
        IngressRoute/syrus IngressRoute/syrus-preview
        PersistentVolumeClaim/syrus-git-mirror-data PersistentVolumeClaim/syrus-search
        Service/syrus-git-history Service/syrus-git-mirror Service/syrus-mysql
        Service/syrus-mysql-lan Service/syrus-preview Service/syrus-web
      ])
      expect(docs.map { |d| d.dig("metadata", "namespace") }.uniq).to eq([ "syrus-test" ])
    end

    it "tags every Syrus image with the single image.tag value" do
      docs, = render("image.tag=feedface12")
      images = docs.flat_map do |d|
        spec = d.dig("spec", "template", "spec") || {}
        (Array(spec["initContainers"]) + Array(spec["containers"])).map { |c| c["image"] }
      end
      syrus = images.select { |i| i.start_with?("ghcr.io/tkadauke/") }

      expect(syrus).not_to be_empty
      expect(syrus).to all(end_with(":feedface12"))
    end

    it "refuses to render without an image tag" do
      Dir.mktmpdir do |dir|
        values = File.join(dir, "untagged.yaml")
        File.write(values, { "image" => { "tag" => "" } }.to_yaml)
        docs, err = render(values: [ example, values ])

        expect(docs).to be_nil
        expect(err).to include("image.tag")
      end
    end

    it "refuses a compute drain window that outlasts the pod's grace period" do
      docs, err = render("workers.compute.shutdownTimeoutSeconds=3600")

      expect(docs).to be_nil
      expect(err).to include("shutdownTimeoutSeconds (3600) must be below terminationGracePeriodSeconds (3600)")
    end

    it "leaves the workers' AppArmor profile alone unless workers.appArmorProfile is set" do
      docs, = render
      worker_workloads(docs).each do |worker|
        context = worker.dig("spec", "template", "spec", "containers", 0, "securityContext")
        expect(context).not_to have_key("appArmorProfile")
        expect(context.dig("capabilities", "add")).to eq([ "SYS_ADMIN" ])
      end
    end

    it "applies the opt-in AppArmor profile to every worker container" do
      docs, err = render("workers.appArmorProfile.type=Localhost", "workers.appArmorProfile.localhostProfile=syrus-worker")
      expect(docs).not_to be_nil, err
      worker_workloads(docs).each do |worker|
        context = worker.dig("spec", "template", "spec", "containers", 0, "securityContext")
        expect(context["appArmorProfile"]).to eq("type" => "Localhost", "localhostProfile" => "syrus-worker")
        expect(context.dig("capabilities", "add")).to eq([ "SYS_ADMIN" ])
      end
    end

    it "exposes the rollout tuning as values" do
      tuning = {
        "workers" => {
          "compute" => {
            "updateStrategy" => { "rollingUpdate" => { "maxSurge" => 1 } },
            "lifecycle" => { "preStop" => { "exec" => { "command" => %w[sleep 5] } } }
          },
          "home" => { "terminationGracePeriodSeconds" => 90 }
        }
      }
      docs = Dir.mktmpdir do |dir|
        File.write(File.join(dir, "tuning.yaml"), tuning.to_yaml)
        render(values: [ example, File.join(dir, "tuning.yaml") ]).first
      end
      compute = docs.find { |d| d.dig("metadata", "name") == "syrus-worker-compute-large" }
      home = docs.find { |d| d.dig("metadata", "name") == "syrus-worker-home" }

      expect(compute.dig("spec", "updateStrategy")).to eq("type" => "RollingUpdate", "rollingUpdate" => { "maxSurge" => 1, "maxUnavailable" => 0 })
      expect(compute.dig("spec", "template", "spec", "containers", 0, "lifecycle")).to eq("preStop" => { "exec" => { "command" => %w[sleep 5] } })
      expect(home.dig("spec", "template", "spec", "terminationGracePeriodSeconds")).to eq(90)
    end

    it "runs one Docker daemon and broker per node and wires every worker to it when container execution is on" do
      docs, err = render("containerExecution.enabled=true", "containerExecution.tag=broker1")
      expect(docs).not_to be_nil, err
      broker = docs.find { |d| d.dig("metadata", "name") == "syrus-exec-broker" }
      pod = broker.dig("spec", "template", "spec")
      dockerd, broker_container = pod["containers"]

      expect(broker["kind"]).to eq("DaemonSet")
      # Two daemons must never share the node's data directory.
      expect(broker.dig("spec", "updateStrategy", "rollingUpdate")).to eq("maxSurge" => 0, "maxUnavailable" => 1)
      expect(dockerd.dig("securityContext", "privileged")).to be(true)
      expect(broker_container["image"]).to eq("ghcr.io/tkadauke/syrus-plugin-container-execution:broker1")
      expect(broker_container["securityContext"]).to be_nil
      expect(broker_container["env"].find { |e| e["name"] == "BROKER_ROOTS" }["value"]).to eq("/syrus-home")
      # The daemon sees the workers' home at the workers' path.
      expect(dockerd["volumeMounts"]).to include("mountPath" => "/syrus-home", "name" => "worker-data")

      worker_workloads(docs).each do |worker|
        container = worker.dig("spec", "template", "spec", "containers", 0)
        env = container["env"].to_h { |e| [ e["name"], e["value"] ] }
        expect(env).to include("SYRUS_CONTAINER_EXECUTION_BROKER" => "unix:/run/syrus-exec/broker.sock",
          "SYRUS_CONTAINER_EXECUTION_BROKER_TOKEN_FILE" => "/run/syrus-exec-token/token")
        expect(container["volumeMounts"].map { |m| m["mountPath"] }).to include("/run/syrus-exec", "/run/syrus-exec-token")
        # No worker ever mounts the daemon itself.
        expect(worker.to_yaml).not_to include("docker.sock", "privileged: true")
      end
    end

    it "adds nothing for container execution by default" do
      docs, = render

      expect(docs.to_yaml).not_to include("exec-broker", "SYRUS_CONTAINER_EXECUTION")
    end

    it "renders the monitors dead-man switch only when enabled" do
      off, off_err = render
      on, on_err = render(
        "monitorsDeadManSwitch.enabled=true",
        "monitorsDeadManSwitch.alertmanagerUrl=http://alertmanager.monitoring.svc:9093"
      )

      expect(off).not_to be_nil, off_err
      expect(objects(off)).not_to include("CronJob/syrus-monitors-dead-man-switch")
      expect(on).not_to be_nil, on_err
      cronjob = on.find { |doc| doc.dig("metadata", "name") == "syrus-monitors-dead-man-switch" }
      expect(cronjob).to include("apiVersion" => "batch/v1", "kind" => "CronJob")
      expect(cronjob.dig("spec", "schedule")).to eq("*/5 * * * *")
      env = cronjob.dig("spec", "jobTemplate", "spec", "template", "spec", "containers", 0, "env").to_h { |entry| [ entry["name"], entry["value"] ] }
      expect(env).to include(
        "HEARTBEAT_URL" => "http://syrus-web:3000/api/v1/monitors/heartbeat",
        "ALERTMANAGER_URL" => "http://alertmanager.monitoring.svc:9093",
        "STALE_AFTER_SECONDS" => "1800"
      )
    end

    # Every worker-image pod shares its node's /syrus-home, and the formal
    # grader reads the Lean toolchain from there: each one seeds it from the
    # image before its main container starts, so no grader downloads Lean.
    it "seeds the Lean toolchain into the worker home before any worker-image pod starts" do
      docs, err = render
      expect(docs).not_to be_nil, err

      pods = docs.select do |d|
        %w[Deployment DaemonSet].include?(d["kind"]) && d.dig("metadata", "name").to_s.match?(/\Asyrus-(worker-|preview)/)
      end
      expect(pods.map { |d| d.dig("metadata", "name") }).to include("syrus-worker-home", "syrus-preview")
      pods.each do |pod|
        init = pod.dig("spec", "template", "spec", "initContainers")
        lean = init.find { |c| c["name"] == "seed-lean" }

        seeds = %w[chown-home seed-mise seed-lean]
        expect(init.map { |c| c["name"] }.select { |name| seeds.include?(name) }).to eq(seeds)
        expect(lean["command"]).to eq([ "/rails/bin/seed-lean-toolchain" ])
        expect(lean["image"]).to eq(init.find { |c| c["name"] == "seed-mise" }["image"])
        expect(lean["env"]).to include("name" => "HOME", "value" => "/syrus-home")
        expect(lean["volumeMounts"]).to eq([ { "mountPath" => "/syrus-home", "name" => "worker-data" } ])
      end
    end

    it "lets containerized graders read the seeded Lean toolchain" do
      docs, err = render("containerExecution.enabled=true", "containerExecution.tag=broker1")
      expect(docs).not_to be_nil, err

      worker = docs.find { |d| d.dig("metadata", "name") == "syrus-worker-home" }
      env = worker.dig("spec", "template", "spec", "containers", 0, "env").to_h { |e| [ e["name"], e["value"] ] }

      expect(env.fetch("SYRUS_CONTAINER_EXECUTION_READ_ONLY_PATHS").split(","))
        .to include("/syrus-home/.local/share/mise", "/syrus-home/.elan")
    end

    it "wires Authelia OIDC credentials only into the web container when configured" do
      docs, err = render("oidc.issuer=https://login.example.test", "secrets.oidc=syrus-oidc")
      expect(docs).not_to be_nil, err
      web = docs.find { |d| d["kind"] == "Deployment" && d.dig("metadata", "name") == "syrus-web" }
      web_container = web.dig("spec", "template", "spec", "containers").find { |c| c["name"] == "syrus-web" }
      env = web_container["env"].to_h { |entry| [ entry["name"], entry ] }

      expect(env.fetch("OIDC_ISSUER")).to eq("name" => "OIDC_ISSUER", "value" => "https://login.example.test")
      expect(env.fetch("OIDC_CLIENT_ID")).to eq("name" => "OIDC_CLIENT_ID", "value" => "syrus")
      expect(env.fetch("OIDC_CLIENT_SECRET")).to eq(
        "name" => "OIDC_CLIENT_SECRET",
        "valueFrom" => { "secretKeyRef" => { "key" => "client_secret", "name" => "syrus-oidc" } }
      )

      other_containers = docs.flat_map do |doc|
        pod = doc.dig("spec", "template", "spec") || {}
        Array(pod["initContainers"]) + Array(pod["containers"])
      end.reject { |container| container.equal?(web_container) }
      expect(other_containers.flat_map { |container| Array(container["env"]) }.map { |entry| entry["name"] })
        .not_to include("OIDC_ISSUER", "OIDC_CLIENT_ID", "OIDC_CLIENT_SECRET")
    end

    it "renders no OIDC environment variables unless both issuer and Secret name are set" do
      unset_docs, unset_err = render
      issuer_only_docs, issuer_only_err = render("oidc.issuer=https://login.example.test")
      secret_only_docs, secret_only_err = render("secrets.oidc=syrus-oidc")

      expect(unset_docs).not_to be_nil, unset_err
      expect(issuer_only_docs).not_to be_nil, issuer_only_err
      expect(secret_only_docs).not_to be_nil, secret_only_err
      [ unset_docs, issuer_only_docs, secret_only_docs ].each do |docs|
        expect(docs.to_yaml).not_to include("OIDC_ISSUER", "OIDC_CLIENT_ID", "OIDC_CLIENT_SECRET")
      end
     end

    describe "external plugin sync" do
      def rails_containers(docs)
        docs.flat_map do |doc|
          pod = doc.dig("spec", "template", "spec") || {}
          (Array(pod["initContainers"]) + Array(pod["containers"])).select do |c|
            Array(c["env"]).any? { |e| e["name"] == "RAILS_MASTER_KEY" }
          end
        end
      end

      def env_names(container) = Array(container["env"]).map { |e| e["name"] }

      it "renders no plugin environment or envFrom by default" do
        docs, err = render
        expect(docs).not_to be_nil, err

        expect(docs.to_yaml).not_to include("SYRUS_PLUGIN_SYNC", "SYRUS_PLUGIN_MANIFEST", "envFrom")
      end

      it "refuses to enable sync without a manifest public key" do
        docs, err = render("plugins.sync.enabled=true")

        expect(docs).to be_nil
        expect(err).to include("plugins.sync.manifestPublicKey is required")
      end

      it "turns the pre-boot sync on for every Rails container, strict only when asked" do
        docs, err = render("plugins.sync.enabled=true", "plugins.sync.manifestPublicKey=a2V5")
        expect(docs).not_to be_nil, err
        containers = rails_containers(docs)

        expect(containers.map { |c| c["name"] }).to include("db-prepare", "syrus-web", "syrus-preview")
        worker_workloads(docs).each do |worker|
          expect(rails_containers([ worker ]).map { |c| c["name"] }).to include("syrus-worker")
        end
        containers.each do |c|
          env = c["env"].to_h { |e| [ e["name"], e["value"] ] }
          expect(env).to include("SYRUS_PLUGIN_SYNC_ENABLED" => "1", "SYRUS_PLUGIN_MANIFEST_PUBLIC_KEY" => "a2V5")
          expect(env_names(c)).not_to include("SYRUS_PLUGIN_SYNC_STRICT")
        end

        strict, = render("plugins.sync.enabled=true", "plugins.sync.manifestPublicKey=a2V5", "plugins.sync.strict=true")
        rails_containers(strict).each { |c| expect(env_names(c)).to include("SYRUS_PLUGIN_SYNC_STRICT") }
      end

      it "adds envFrom for each plugin Secret on every container that boots Rails" do
        docs, err = render("plugins.envFromSecrets[0]=sitehost-config", "plugins.envFromSecrets[1]=other")
        expect(docs).not_to be_nil, err
        containers = rails_containers(docs)

        expect(containers.map { |c| c["name"] }).to include("db-prepare", "syrus-web", "syrus-worker", "syrus-preview")
        containers.each do |c|
          expect(c["envFrom"]).to eq([ { "secretRef" => { "name" => "sitehost-config" } }, { "secretRef" => { "name" => "other" } } ])
        end
      end

      it "runs db-prepare through the image entrypoint so plugin sync precedes migrations" do
        docs, = render
        web = docs.find { |d| d["kind"] == "Deployment" && d.dig("metadata", "name") == "syrus-web" }
        prepare = web.dig("spec", "template", "spec", "initContainers").find { |c| c["name"] == "db-prepare" }

        expect(prepare["command"].first).to eq("/rails/bin/docker-entrypoint")
        expect(prepare["command"].last).to include("rails db:prepare")
      end
    end

    it "drops MySQL and points every Rails process at an external database when mysql is disabled" do
      docs, = render("mysql.enabled=false", "database.host=db.example.internal")
      web = docs.find { |d| d["kind"] == "Deployment" && d.dig("metadata", "name") == "syrus-web" }
      db_host = web.dig("spec", "template", "spec", "containers", 0, "env").find { |e| e["name"] == "DB_HOST" }

      expect(objects(docs).grep(/mysql/)).to be_empty
      init = web.dig("spec", "template", "spec", "initContainers").map { |c| c["name"] }
      expect(init).to include("db-prepare")
      expect(init.grep(/mysql/)).to be_empty
      expect(db_host["value"]).to eq("db.example.internal")
    end

    it "validates against the Kubernetes schemas when kubeconform is installed" do
      skip "kubeconform is not installed" unless described_class.kubeconform_available?

      out, = Open3.capture2("helm", "template", "syrus", described_class::CHART, "-f", example)
      report, status = Open3.capture2e(*described_class.kubeconform_command, stdin_data: out)

      expect(status).to be_success, report
    end

    # The worker image validates offline against a fixed schema set, with
    # -ignore-missing-schemas for the Traefik CRDs; a new core kind in the
    # chart must come with its schema in the Dockerfile, or it would be
    # silently skipped.
    it "has a baked schema for every core kind the chart renders" do
      schema_dir = described_class.kubeconform_schema_dir
      skip "no baked kubeconform schemas at #{described_class::IMAGE_SCHEMA_DIR}" unless schema_dir

      docs, err = render
      expect(docs).not_to be_nil, err
      needed = docs.filter_map { |doc| described_class.schema_file_for(doc["apiVersion"], doc["kind"]) }.uniq.sort

      expect(needed.reject { |file| File.exist?(File.join(schema_dir, file)) }).to be_empty
    end
  end

  describe "equivalence with the production manifests" do
    let(:infra) { described_class.infra_root }
    let(:environment_values) { described_class.environment_values(infra) }

    before do
      skip "helm is not installed" unless described_class.helm_available?
      skip "no infrastructure checkout at #{infra} (set SYRUS_INFRA_REPO)" unless File.directory?(File.join(infra, ".git"))
      skip "no environment values at #{environment_values} (set SYRUS_HELM_VALUES)" unless File.exist?(environment_values)
    end

    it "renders the committed production kustomization, apart from the documented differences" do
      tag = "0123456789"
      result = described_class.new(
        reference: described_class.reference_yaml(infra, revision: "HEAD"),
        rendered: described_class.render(values: [ described_class::EXAMPLE_VALUES, environment_values ], tag: tag),
        tag: tag,
      ).compare

      expect(result).to be_identical, result.report
    end
  end
end
