module Actions
  module Providers
    class Account
      KEY = "account"
      RECORDS = {
        "removePasskey" => [ "passkey", :nickname, ->(user) { user.passkeys } ],
        "sendTest" => [ "device", :device_name, ->(user) { user.mobile_devices.active } ],
        "unregister" => [ "device", :device_name, ->(user) { user.mobile_devices } ],
        "disconnectPlatform" => [ "platform", :platform, ->(user) { user.platform_identities.where(platform: PlatformIdentity.available_platforms) } ],
        "inputSources" => [ "repository", :name, ->(user) { Repository.accessible_to(user).merge(Repository.writable_by(user)).active } ],
        "removeDocument" => [ "document", :title, ->(user) { user.documents } ],
        "revokeBridge" => [ "bridge", :name, ->(user) { user.mcp_bridge_tokens.active } ]
      }.freeze

      def self.discover(context) = new(context.user, context).discover
      def self.lookup(key, query, context) = new(context.user, context).lookup(key, query)
      def self.revision(record) = record.updated_at.utc.iso8601(6)

      def self.destroy!(key, account, id, revision)
        type, _, scope = RECORDS.fetch(key)
        Syrus::Host::Actions.with_targets!(
          provider: self, command: "core.account.#{key}", account: account.to_i, type:, scope:,
          targets: [ { type:, id: id.to_s, revision: } ], eligible: ->(*) { true }, revision: method(:revision)
        ) { |_, records| records.first.destroy! }
      end

      def initialize(user, context = nil)
        @context = context
        @user = user
      end

      def credential_actions
        { revision: self.class.revision(@user), clearable: saved, test_gemini: !!gemini_probe }
      end

      def clearable?(credential) = saved.include?(credential)

      def gemini_probe
        handler = probes["gemini_api_key"]
        handler if handler.respond_to?(:key)
      end

      def self.clear!(account, credential, revision)
        Syrus::Host::Actions.with_targets!(
          provider: self, command: "core.account.clearCredential", account: account.to_i, type: "clearCredential",
          targets: [ { type: "clearCredential", id: account.to_s, revision: } ],
          scope: ->(user) { User.where(id: user.id) }, revision: method(:revision),
          eligible: ->(_, user) { new(user).clearable?(credential) }
        ) { |_, records| records.first.clear_credential!(credential) }
      end

      def discover
        commands = %w[security registerPasskey timeZone notifications reorderSidebar addDocument].index_with(true)
        commands["resetTours"] = true if @user.seen_tours.present?
        tour = @context.focus
        if tour && tour[:type] == "tour" && %w[dashboard job_detail chat].include?(tour[:id]) && !Array(@user.seen_tours).include?(tour[:id])
          commands["dismissTour"] = true
        end
        commands["linkPlatform"] = true if platforms.any?
        commands["sendTest"] = if !MobileDevices::PushDelivery.client.configured?
          I18n.t("mobile_devices.test_push.not_configured")
        elsif !@user.mobile_devices.active.exists?
          I18n.t("mobile_devices.test_push.no_devices")
        else
          true
        end
        %w[removePasskey unregister disconnectPlatform removeDocument inputSources].each do |key|
          break if @context.cancelled?
          next if key == "inputSources" && Syrus::Plugin::ServiceProvider.providers(:input_source).empty?
          scope = RECORDS.fetch(key).last.call(@user)
          current = @context.current
          if key == "inputSources" && current && current[:type] == "repository"
            repository = scope.find_by(id: current[:id])
            commands[key] = true if repository && self.class.revision(repository) == current[:revision]
          else
            commands[key] = true if scope.exists?
          end
        end
        if %r{\A(?:/app-shell)?/credentials(?:/edit)?/?\z}.match?(@context.route)
          commands.merge!(credentials)
        end
        commands
      end

      def lookup(key, query)
        return [] if @context.cancelled?
        return records(key, query) if RECORDS.key?(key)

        choices = {
          "linkPlatform" => -> { platforms },
          "clearCredential" => -> { credential_choices(saved) },
          "testCredential" => -> { credential_choices(testable) },
          "rotateToken" => -> { tokens(query) },
          "revokeToken" => -> { tokens(query) },
          "recheck" => -> { providers },
          "override" => -> { providers }
        }[key]
        return [] unless choices

        choices.call.filter_map do |id, label, revision|
          next unless query == "@#{id}" || label.downcase.include?(query.downcase)
          { type: key, id: id.to_s, label:, revision: revision || self.class.revision(@user) }
        end
      end

      private

      def records(key, query)
        type, column, scope = RECORDS.fetch(key)
        relation = scope.call(@user)
        if query.match?(/\A@\d+\z/)
          relation = relation.where(id: query.delete_prefix("@"))
        elsif query.present?
          pattern = "%#{ActiveRecord::Base.sanitize_sql_like(query.downcase)}%"
          relation = relation.where("LOWER(#{column}) LIKE ?", pattern)
        end
        relation.reorder(:id).limit(@context.limit).map do |row|
          name = key == "inputSources" ? row.slug : row[column]
          { type:, id: row.id.to_s, label: "#{name.to_s.first(230)} ##{row.id}".strip, revision: self.class.revision(row) }
        end
      end

      def credentials
        commands = %w[updateCredentials testGithub createToken createBridge].index_with(true)
        commands["createDesktop"] = true if @user.api_token.blank?
        commands["clearCredential"] = true if saved.any?
        commands["testCredential"] = true if testable.any?
        commands["testGemini"] = true if gemini_probe
        commands["testClaude"] = true if probes["claude_oauth_token"].respond_to?(:cli_ready)
        commands["connectClaude"] = true if agents.include?("claude")
        commands["connectCodex"] = true if agents.include?("codex")
        commands["rotateToken"] = commands["revokeToken"] = true if @user.api_token.present? || @user.user_api_tokens.exists?
        commands["recheck"] = commands["override"] = true if agents.any?
        commands["revokeBridge"] = true if @user.mcp_bridge_tokens.active.exists?
        commands
      end

      def agents = @agents ||= User.agent_providers
      def providers = agents.map { |key| [ key, key.titleize ] }

      # The setup wizard also probes disabled plugins. Actions are available
      # only for enabled contributors.
      def probes
        @probes ||= begin
          context = Syrus::Plugin::Context::ToolkitCredentialContext.new(user: @user)
          entries = Syrus::Plugin::Dispatch.call(:toolkit, :credential_probes, context)
          entries.to_h { |entry| [ entry.credential, entry.handler ] }.merge(CredentialProbe::CREDENTIAL_PROBE_METHODS)
        end
      end

      def saved
        @saved ||= User::CLEARABLE_CREDENTIALS.keys.select do |key|
          @user.public_send(key).present? && probes.key?(key)
        end
      end

      def testable = saved + (probes.key?("agy") ? [ "agy" ] : [])
      def credential_choices(keys) = keys.map { |key| [ key, I18n.t("api.credentials.labels.#{key}", default: key.titleize) ] }

      def platforms
        linked = @user.platform_identities.pluck(:platform)
        (PlatformIdentity.available_platforms - linked).filter_map do |key|
          [ key, key.titleize ] if PlatformIdentity::PlatformConfig::Base.for(key).configured?
        end
      end

      def tokens(query)
        scope = @user.user_api_tokens
        scope = if query.match?(/\A@\d+\z/)
          scope.where(id: query.delete_prefix("@"))
        else
          scope.where("LOWER(name) LIKE ?", "%#{ActiveRecord::Base.sanitize_sql_like(query.downcase)}%")
        end
        rows = scope.order(:id).limit(@context.limit).map { |row| [ row.id, row.name, self.class.revision(row) ] }
        rows.unshift([ "default", "Default" ]) if @user.api_token.present?
        rows
      end
    end
  end
end
