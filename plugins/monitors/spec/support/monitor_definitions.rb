# Shared builders for the Monitors specs. Definitions are plain hashes with
# string keys, the shape the rule service stores.
module MonitorDefinitions
  # A target whose credentials the specs never need to look up.
  def build_target(**attributes)
    Monitors::Target.new({
      name: "staging",
      base_url: "https://staging.example.com",
      allowed_hosts: [ "api.example.com" ],
      credential_refs: [ { "name" => "api", "credential" => "staging-api-token" } ]
    }.merge(attributes))
  end

  def create_target(**attributes)
    target = build_target(**attributes)
    target.credential_refs = target.credential_refs.map do |ref|
      credentials = CredentialStore::Credential.active.where(name: ref["credential"]).where("expires_at IS NULL OR expires_at > ?", Time.current).limit(2).to_a
      credentials.one? ? ref.merge("credential_id" => credentials.first.id) : ref
    end
    target.tap(&:save!)
  end

  # A credential lookup that finds every credential.
  def found_credentials = ->(_name) { :ok }

  def health_step(**overrides)
    {
      "id" => "health",
      "type" => "http",
      "config" => { "method" => "GET", "path" => "/health", "timeout_ms" => 5_000 },
      "assertions" => [
        { "id" => "status_ok", "type" => "status", "op" => "equals", "value" => 200 },
        { "id" => "state_ok", "type" => "json", "path" => "$.state", "op" => "equals", "value" => "ok" },
        { "id" => "fast", "type" => "latency", "max_ms" => 800 }
      ],
      "extracts" => []
    }.merge(overrides)
  end

  def definition(*steps, teardown: [], **extra)
    { "steps" => steps.presence || [ health_step ], "teardown" => teardown }.merge(extra.transform_keys(&:to_s))
  end

  # A dry run that always counts as passed, for specs about something other
  # than the dry-run rule. The rule itself is covered by dry_run_spec.
  def passed_dry_run = ->(**) { }

  def service(lookup = found_credentials) = Monitors::RuleService.new(credential_lookup: lookup, dry_run_proof: passed_dry_run)
end

RSpec.configure { |config| config.include MonitorDefinitions, :monitors }
