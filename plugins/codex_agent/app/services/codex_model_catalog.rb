# The models a Codex account can use, as Codex itself last fetched them into
# `<CODEX_HOME>/models_cache.json` (`{"fetched_at": ..., "models": [{"slug":
# ...}, ...]}`). Codex refreshes the file from the provider's model catalog for
# the signed-in account before it starts a turn.
#
# It is the one structured answer to "does this account still serve model X?"
# that survives `codex exec --json`: that stream keeps only an error's message
# and drops Codex's own error info, so a provider that retires a model shows up
# as nothing but prose. CodexErrorClassifier reads structure only, by design,
# and never classifies prose -- this catalog is how a refusal is recognised
# without reading it.
class CodexModelCatalog
  FILENAME = "models_cache.json".freeze

  def self.for(codex_home)
    new(codex_home)
  end

  def initialize(codex_home)
    @path = codex_home.present? ? File.join(codex_home.to_s, FILENAME) : nil
  end

  # true or false when the catalog answers, nil when there is no catalog to
  # ask: a missing, unreadable or empty file is no evidence either way.
  def includes?(model)
    model = model.to_s.strip
    return nil if model.empty?

    slugs = model_slugs
    return nil if slugs.blank?

    slugs.include?(model)
  end

  private

  def model_slugs
    return nil unless @path && File.file?(@path)

    models = JSON.parse(File.read(@path))["models"]
    return nil unless models.is_a?(Array)

    models.filter_map { |entry| entry["slug"].to_s.strip.presence if entry.is_a?(Hash) }
  rescue JSON::ParserError, SystemCallError, TypeError
    nil
  end
end
