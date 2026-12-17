# frozen_string_literal: true

require "open3"
require "yaml"

module Deploy
  # Proves the Helm chart under deploy/helm/syrus renders what production runs.
  #
  # The reference is the infrastructure repository's rendered kustomization
  # (the YAML Flux applies today), read at a git revision or from its working
  # tree. Both sides are parsed, the documented differences below are applied,
  # and what remains is compared as data: map keys are order-free, list order
  # is significant (env order, container order and args order all are, to a
  # pod).
  #
  # Every intentional difference is a named rule, so a report of "identical"
  # always means "identical apart from exactly these", and a new difference
  # has to be written down here before it can pass.
  class HelmChartEquivalence
    CHART = File.expand_path("../../deploy/helm/syrus", __dir__)
    EXAMPLE_VALUES = File.join(CHART, "examples/production-values.yaml")
    KUSTOMIZATION_DIR = "apps/production/syrus"

    # Images whose tag Flux overrides today through the `apps` Kustomization's
    # `spec.images`; the chart sets the same tag through image.tag.
    SYRUS_IMAGES = %w[
      ghcr.io/tkadauke/syrus
      ghcr.io/tkadauke/syrus-worker-dev
      ghcr.io/tkadauke/syrus-plugin-git-mirror
    ].freeze

    # Rails credentials that are inline literals in the reference and a
    # Secret reference in the chart.
    RAILS_SECRET_KEYS = { "RAILS_MASTER_KEY" => "master_key", "SECRET_KEY_BASE" => "secret_key_base" }.freeze

    HELM_LABELS = %w[app.kubernetes.io/name app.kubernetes.io/instance app.kubernetes.io/managed-by helm.sh/chart].freeze

    # What the cutover adds to the reference so Helm may adopt each object and
    # Flux leaves it in place when the Kustomization stops listing it.
    ADOPTION_ANNOTATIONS = %w[
      meta.helm.sh/release-name meta.helm.sh/release-namespace kustomize.toolkit.fluxcd.io/prune
    ].freeze

    DIFFERENCES = {
      out_of_chart: "Namespace, Secrets and the mysqldump backup CronJob stay in the infrastructure repo",
      flux_image_tag: "the reference's images are untagged and Flux's Kustomization spec.images sets the tag; the chart sets it from image.tag",
      rails_secrets: "RAILS_MASTER_KEY and SECRET_KEY_BASE are inline literals in the reference; the chart reads them from the rails Secret",
      helm_labels: "every top-level object carries the standard Helm labels (and app: syrus where the reference had none)",
      keep_pvcs: "chart-created PVCs carry helm.sh/resource-policy: keep",
      adoption_metadata: "during the cutover the reference carries Helm's adoption label and annotations and Flux's prune: disabled"
    }.freeze

    Document = Struct.new(:kind, :name, :body) do
      def key = "#{kind}/#{name}"
    end

    Result = Struct.new(:missing, :extra, :changed) do
      def identical? = missing.empty? && extra.empty? && changed.empty?

      def report
        lines = []
        missing.each { |key| lines << "only in the reference: #{key}" }
        extra.each { |key| lines << "only in the chart: #{key}" }
        changed.each do |key, diffs|
          lines << "#{key}:"
          diffs.each { |d| lines << "  #{d}" }
        end
        lines.join("\n")
      end
    end

    def self.helm_available? = system("helm", "version", out: File::NULL, err: File::NULL) || false

    KUBECONFORM = ENV.fetch("KUBECONFORM", "kubeconform")
    # The worker toolchain image bakes checksummed schemas for the kinds the
    # chart renders here (see the Dockerfile's worker-deps stage), so graders
    # validate offline. Without it kubeconform uses its default online catalog.
    IMAGE_SCHEMA_DIR = "/opt/kubeconform/schemas"
    SCHEMA_FILE_TEMPLATE = "{{ .ResourceKind }}{{ .KindSuffix }}.json"

    def self.kubeconform_available? = system(KUBECONFORM, "-v", out: File::NULL, err: File::NULL) || false

    def self.kubeconform_schema_dir
      dir = ENV.fetch("SYRUS_KUBECONFORM_SCHEMA_DIR", IMAGE_SCHEMA_DIR)
      File.directory?(dir) ? dir : nil
    end

    def self.kubeconform_command
      command = [ KUBECONFORM, "-strict", "-summary", "-ignore-missing-schemas" ]
      dir = kubeconform_schema_dir
      command.push("-schema-location", File.join(dir, SCHEMA_FILE_TEMPLATE)) if dir
      command
    end

    # kubeconform's schema file name for a rendered object, or nil for a
    # custom resource (an API group with a dot), which has no schema here.
    def self.schema_file_for(api_version, kind)
      group, version = api_version.include?("/") ? api_version.split("/", 2) : [ nil, api_version ]
      return nil if group&.include?(".")

      [ kind.downcase, group, version ].compact.join("-") + ".json"
    end

    # The infrastructure repository checkout the reference is read from.
    def self.infra_root = ENV.fetch("SYRUS_INFRA_REPO", File.expand_path("~/code/greenacres"))

    # The environment's own values file: the one its HelmRelease installs
    # with, holding the real hostnames, node names and LAN addresses this
    # public repository must not. It is layered over the example values, so
    # it may also carry only those private identifiers.
    def self.environment_values(infra = infra_root)
      ENV.fetch("SYRUS_HELM_VALUES", File.join(infra, "#{KUSTOMIZATION_DIR}-helm-values.yaml"))
    end

    # +reference+ is a list of YAML strings (the reference kustomization's
    # resources); +rendered+ is `helm template` output.
    def initialize(reference:, rendered:, tag:, rails_secret: "syrus-rails")
      @reference = reference
      @rendered = rendered
      @tag = tag
      @rails_secret = rails_secret
    end

    def compare
      expected = index(@reference.flat_map { |yaml| parse(yaml) }.map { |doc| expected_form(doc) }.compact)
      actual = index(parse(@rendered).map { |doc| actual_form(doc) })

      changed = (expected.keys & actual.keys).sort.filter_map do |key|
        diffs = diff(expected[key].body, actual[key].body)
        [key, diffs] unless diffs.empty?
      end
      Result.new((expected.keys - actual.keys).sort, (actual.keys - expected.keys).sort, changed)
    end

    # ---- reading ---------------------------------------------------------

    # The reference kustomization's resources, at a git revision or (nil) the
    # working tree.
    def self.reference_yaml(root, revision: "HEAD")
      read = lambda do |path|
        if revision
          out, status = Open3.capture2("git", "-C", root, "show", "#{revision}:#{path}")
          raise "cannot read #{path} at #{revision} in #{root}" unless status.success?

          out
        else
          File.read(File.join(root, path))
        end
      end
      kustomization = YAML.safe_load(read.call("#{KUSTOMIZATION_DIR}/kustomization.yaml"))
      kustomization.fetch("resources").map { |file| read.call("#{KUSTOMIZATION_DIR}/#{file}") }
    end

    def self.render(values:, tag:, namespace: "syrus-production", chart: CHART)
      args = ["helm", "template", "syrus", chart, "--namespace", namespace]
      values.each { |file| args.push("-f", file) }
      args.push("--set", "image.tag=#{tag}")
      out, err, status = Open3.capture3(*args)
      raise "helm template failed: #{err}" unless status.success?

      out
    end

    private

    def parse(yaml)
      YAML.load_stream(yaml).compact.map do |body|
        Document.new(body.fetch("kind"), body.dig("metadata", "name"), body)
      end
    end

    def index(docs)
      docs.each_with_object({}) do |doc, by_key|
        raise "duplicate #{doc.key}" if by_key.key?(doc.key)

        by_key[doc.key] = doc
      end
    end

    # ---- documented differences ------------------------------------------

    def expected_form(doc)
      return nil if out_of_chart?(doc)

      body = deep_copy(doc.body)
      strip_adoption_metadata(body.fetch("metadata"))
      each_container(body) do |container|
        container["image"] = pin_tag(container["image"]) if container["image"]
        container["env"]&.map! { |var| rails_secret_ref(var) }
      end
      Document.new(doc.kind, doc.name, body)
    end

    def actual_form(doc)
      body = deep_copy(doc.body)
      metadata = body.fetch("metadata")
      labels = metadata["labels"] || {}
      HELM_LABELS.each { |label| labels.delete(label) }
      labels.delete("app") if labels["app"] == "syrus" && !reference_label?(doc)
      labels.empty? ? metadata.delete("labels") : metadata["labels"] = labels
      if doc.kind == "PersistentVolumeClaim" && metadata["annotations"]
        metadata["annotations"].delete("helm.sh/resource-policy")
        metadata.delete("annotations") if metadata["annotations"].empty?
      end
      Document.new(doc.kind, doc.name, body)
    end

    def strip_adoption_metadata(metadata)
      metadata["labels"]&.delete("app.kubernetes.io/managed-by")
      metadata.delete("labels") if metadata["labels"]&.empty?
      ADOPTION_ANNOTATIONS.each { |annotation| metadata["annotations"]&.delete(annotation) }
      metadata.delete("annotations") if metadata["annotations"]&.empty?
    end

    def out_of_chart?(doc)
      %w[Namespace Secret].include?(doc.kind) || (doc.kind == "CronJob" && doc.name.end_with?("-mysql-backup"))
    end

    # Whether the reference object carried a top-level app: syrus label.
    def reference_label?(doc)
      @reference_labels ||= @reference.flat_map { |yaml| parse(yaml) }
        .select { |d| d.body.dig("metadata", "labels", "app") == "syrus" }
        .map(&:key)
      @reference_labels.include?(doc.key)
    end

    def pin_tag(image)
      repository = image.sub(/:[^:\/]+\z/, "")
      SYRUS_IMAGES.include?(repository) ? "#{repository}:#{@tag}" : image
    end

    def rails_secret_ref(var)
      key = RAILS_SECRET_KEYS[var["name"]]
      return var unless key && var.key?("value")

      { "name" => var["name"], "valueFrom" => { "secretKeyRef" => { "key" => key, "name" => @rails_secret } } }
    end

    def each_container(body, &block)
      spec = body.dig("spec", "template", "spec") || body.dig("spec", "jobTemplate", "spec", "template", "spec")
      return unless spec

      (Array(spec["initContainers"]) + Array(spec["containers"])).each(&block)
    end

    # ---- comparison ------------------------------------------------------

    def diff(expected, actual, path = "")
      if expected.is_a?(Hash) && actual.is_a?(Hash)
        (expected.keys | actual.keys).sort.flat_map do |key|
          child = path.empty? ? key.to_s : "#{path}.#{key}"
          if !actual.key?(key) then ["#{child}: only in the reference (#{summarize(expected[key])})"]
          elsif !expected.key?(key) then ["#{child}: only in the chart (#{summarize(actual[key])})"]
          else diff(expected[key], actual[key], child)
          end
        end
      elsif expected.is_a?(Array) && actual.is_a?(Array)
        return ["#{path}: #{expected.length} items in the reference, #{actual.length} in the chart (#{list_names(expected)} vs #{list_names(actual)})"] if expected.length != actual.length

        expected.zip(actual).each_with_index.flat_map { |(e, a), i| diff(e, a, "#{path}[#{item_name(e, i)}]") }
      elsif expected == actual
        []
      elsif expected.is_a?(String) && actual.is_a?(String) && (expected.include?("\n") || actual.include?("\n"))
        # Embedded scripts: name the first line that differs.
        e_lines = expected.lines
        a_lines = actual.lines
        line = e_lines.zip(a_lines).index { |e, a| e != a } || [e_lines.length, a_lines.length].min
        ["#{path}: differs from line #{line + 1}: reference #{summarize(e_lines[line]&.chomp)}, chart #{summarize(a_lines[line]&.chomp)}"]
      else
        ["#{path}: reference #{summarize(expected)}, chart #{summarize(actual)}"]
      end
    end

    def item_name(item, index) = item.is_a?(Hash) && item["name"] ? item["name"] : index
    def list_names(list) = list.each_with_index.map { |item, i| item_name(item, i) }.join(",")

    def summarize(value)
      text = value.inspect
      text.length > 80 ? "#{text[0, 77]}..." : text
    end

    def deep_copy(value) = Marshal.load(Marshal.dump(value))
  end
end
