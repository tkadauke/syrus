require "uri"

module Monitors
  # What a monitor checks: a named base URL, the hosts steps may reach, named
  # references to credential-store credentials and an optional revision
  # source (an HTTP request plus a JSON path that reports the deployed
  # revision). Secrets never live here, only the names of credentials. A target
  # may be linked to the repository its app is built from; that is where an
  # investigation's fix Jobs are filed.
  class Target < Syrus::Host::Record
    self.table_name = "monitors_targets"

    NAME_MAX_LENGTH = 120
    REF_PATTERN = /\A[a-z][a-z0-9_]*\z/
    HOST_PATTERN = /\A[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:\d{1,5})?\z/
    REVISION_METHODS = %w[GET POST].freeze
    REVISION_KEYS = %w[method path json_path credential headers].freeze

    has_many :monitors,
      class_name: "Monitors::Monitor",
      foreign_key: :target_id,
      inverse_of: :target,
      dependent: :restrict_with_error

    has_many :deploy_events,
      class_name: "Monitors::DeployEvent",
      foreign_key: :target_id,
      inverse_of: :target,
      dependent: :delete_all

    attribute :allowed_hosts, :json, default: -> { [] }
    attribute :credential_refs, :json, default: -> { [] }
    attribute :revision_source, :json

    before_validation :normalize

    validates :name, presence: true, length: { maximum: NAME_MAX_LENGTH }, uniqueness: true
    validate :base_url_is_http
    validate :allowed_hosts_are_hosts
    validate :credential_refs_are_valid
    validate :revision_source_is_valid
    validate :repository_exists

    # The repository fix Jobs for this target are filed on, if one is linked.
    def repository
      return nil if repository_id.nil?

      Syrus::Host::RepositoryRecord.find_by(id: repository_id)
    end

    # The names a step may use for `credential`.
    def credential_ref_names = credential_refs.map { |ref| ref["name"] }

    def credential_name_for(ref_name)
      credential_refs.find { |ref| ref["name"] == ref_name }&.dig("credential")
    end

    def host_allowed?(host)
      allowed_hosts.include?(host.to_s.downcase)
    end

    def base_host
      uri = parsed_base_url
      return nil unless uri

      uri.port == uri.default_port ? uri.host.to_s.downcase : "#{uri.host.to_s.downcase}:#{uri.port}"
    end

    private

    def parsed_base_url
      URI.parse(base_url.to_s)
    rescue URI::InvalidURIError
      nil
    end

    def normalize
      self.name = name.to_s.strip if name
      self.base_url = base_url.to_s.strip.chomp("/") if base_url
      hosts = Array(allowed_hosts).map { |host| host.to_s.strip.downcase }.reject(&:empty?)
      hosts.unshift(base_host) if base_host
      self.allowed_hosts = hosts.uniq
      self.credential_refs = Array(credential_refs).map { |ref| ref.respond_to?(:to_h) ? ref.to_h.stringify_keys : ref }
      self.revision_source = revision_source.to_h.stringify_keys if revision_source.respond_to?(:to_h) && revision_source.present?
    end

    def base_url_is_http
      uri = parsed_base_url
      return if uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil?

      errors.add(:base_url, :not_http_url)
    end

    def allowed_hosts_are_hosts
      allowed_hosts.each do |host|
        errors.add(:allowed_hosts, :host_invalid, host: host) unless host.match?(HOST_PATTERN)
      end
    end

    def credential_refs_are_valid
      unless credential_refs.is_a?(Array) && credential_refs.all?(Hash)
        errors.add(:credential_refs, :not_a_list_of_references)
        return
      end
      names = credential_refs.map { |ref| ref["name"] }
      credential_refs.each do |ref|
        errors.add(:credential_refs, :reference_name_invalid, name: ref["name"]) unless ref["name"].to_s.match?(REF_PATTERN)
        errors.add(:credential_refs, :credential_missing, name: ref["name"]) if ref["credential"].to_s.strip.empty?
      end
      errors.add(:credential_refs, :reference_name_duplicate) if names.uniq.size != names.size
    end

    def repository_exists
      errors.add(:repository_id, :repository_unknown) if repository_id.present? && repository.nil?
    end

    def revision_source_is_valid
      return if revision_source.blank?

      unless revision_source.is_a?(Hash)
        errors.add(:revision_source, :not_a_request)
        return
      end
      unknown = revision_source.keys - REVISION_KEYS
      errors.add(:revision_source, :key_unknown, key: unknown.first) if unknown.any?
      errors.add(:revision_source, :method_invalid) unless REVISION_METHODS.include?(revision_source["method"].to_s.upcase)
      errors.add(:revision_source, :path_invalid) unless revision_source["path"].to_s.start_with?("/")
      errors.add(:revision_source, :json_path_invalid) unless revision_source["json_path"].to_s.start_with?("$")
      credential = revision_source["credential"]
      errors.add(:revision_source, :credential_not_on_target, name: credential) if credential.present? && credential_ref_names.exclude?(credential)
    end
  end
end
