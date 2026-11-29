require "monitor"

module Syrus
  # Runs plugin installs, and re-runs them when the active plugin set changes.
  #
  # The registry used to be pure pull: every use site asked
  # `PluginRegistry.providers_for(...)` and re-derived the answer, and anything
  # expensive enough to cache had to be invalidated by hand. That produced a
  # steady supply of staleness bugs -- constants frozen at autoload, generation
  # counters, order-dependent leaks -- and, because nothing was ever installed,
  # disabling a plugin never actually removed anything.
  #
  # An installer instead *performs* the install and hands back the teardown
  # (see EffectScope). This is deliberately not Cordis's one-shot mount: Syrus
  # runs web pods, worker pods, MCP sidecars and `rails runner` as separate
  # processes, and an install performed in one cannot be disposed by an admin
  # click served by another. So each process syncs against the current plugin
  # state and re-applies when it moves -- useEffect-with-deps rather than a
  # fiber mount.
  # Lifetimes, so this does not get merged with Syrus::Plugin::EffectRegistry:
  # installs here are disposed and re-applied whenever the active plugin set
  # moves, while an EffectRegistry cleanup lives until its own plugin's
  # lifecycle events. Both are EffectScopes underneath; only the trigger
  # differs.
  module Installer
    # `requires` says what has to be true of `plugin` for the install to run:
    # :enabled (the plugin is on now) or :ever_enabled (it is on now, or has
    # been at some point here).
    Registration = Struct.new(:label, :plugin, :requires, :install, keyword_init: true)

    # A Monitor rather than a Mutex because installs re-enter: an install block
    # can touch a registry that is autoloaded for the first time right then,
    # and a KindRegistry defines its own installer entry when it is
    # constructed. With a plain Mutex that raised
    # `ThreadError: deadlock; recursive locking` inside apply!, which is
    # rescued per-registration -- so every scoped effect silently failed to
    # install while sync! still recorded the fingerprint as applied.
    @mutex = Monitor.new
    @registrations = {}
    @scope = nil
    @applied_fingerprint = nil
    @applied_revision = 0

    class << self
      # Label-keyed so a Zeitwerk reload replaces an installer rather than
      # stacking a second copy of it.
      #
      # `plugin:` scopes the install to that plugin being enabled, which is the
      # common case — it saves every plugin writing the same guard, and means
      # disabling the plugin disposes its installs without the plugin having to
      # notice.
      def define(label, plugin: nil, requires: :enabled, &install)
        @mutex.synchronize do
          @registrations[label.to_s] = Registration.new(
            label: label.to_s, plugin: plugin&.to_s, requires: requires&.to_sym, install: install
          )
          @applied_fingerprint = nil
        end
      end

      def defined_labels = @mutex.synchronize { @registrations.keys.dup }

      # Moves every time the installed effects are disposed or re-applied, so
      # a caller that synced earlier can tell whether what is installed now is
      # still what it synced -- without paying for another sync to find out.
      def applied_revision = @mutex.synchronize { @applied_revision }

      # Cheap on the hot path: computes the fingerprint and returns unless it
      # moved. Callers may treat this as "make sure what is installed matches
      # what is enabled".
      def sync!
        # An install that reads a registry which itself syncs on read would
        # otherwise deadlock on a non-reentrant mutex. Nested calls are a
        # no-op: the outer apply! is already installing.
        return false if Thread.current[:syrus_installer_applying]

        current = fingerprint

        @mutex.synchronize do
          return false if @applied_fingerprint == current

          # Resolved before anything is disposed: if enablement cannot be read,
          # the installed effects stay exactly as they are and the next sync
          # tries again, rather than installing every plugin or none.
          begin
            active = enabled_plugin_names
          rescue Syrus::PluginRegistry::EnablementUnavailable => e
            Rails.logger.warn("[Syrus::Installer] keeping installed effects: #{e.message}")
            return false
          end

          Thread.current[:syrus_installer_applying] = true
          begin
            apply!(current, active)
          ensure
            Thread.current[:syrus_installer_applying] = nil
          end
          true
        end
      end

      # Disposes everything and forgets the applied state, so the next sync!
      # reinstalls from scratch. Used by the spec harness and by reset!.
      def reset!
        @mutex.synchronize do
          @scope&.dispose
          @scope = nil
          @applied_fingerprint = nil
          @applied_revision += 1
        end
      end

      # Registrations are made once, where the registering code loads, so
      # clearing them permanently is not recoverable inside a running process.
      # Specs that need an empty installer take a snapshot and put it back.
      def snapshot = @mutex.synchronize { @registrations.dup }

      def restore(snapshot)
        @mutex.synchronize do
          @scope&.dispose
          @scope = nil
          @applied_fingerprint = nil
          @applied_revision += 1
          @registrations = snapshot.dup
        end
      end

      def clear_registrations!
        restore({})
      end

      private

      # Cheap tuple compare, because this runs on every kind-table read.
      # Same-process enable/disable bumps the generation directly; a disable in
      # another process bumps it when the plugin-record cache expires and the
      # enabled set turns out to have changed (see
      # PluginRegistry#plugin_records_by_name). Beta mode is part
      # of the dependency set too: flipping it changes which registered plugins
      # are active even when no PluginRecord row moves.
      def fingerprint
        [ Syrus::PluginRegistry.generation, Syrus::PluginRegistry.beta_mode_enabled? ]
      end

      # The registry answers for a fresh database (declared defaults) and an
      # asset build (every plugin) itself. Anything it cannot read raises
      # PluginRegistry::EnablementUnavailable, which apply! never reaches: sync!
      # resolves the set first and leaves the applied effects alone.
      #
      # Enabled means what providers_for means by it: switched on *and*
      # healthy. A while_enabled effect is a contribution like any provider (a
      # chat session rehydrator, a credential probe, a chat extension), so a
      # plugin that is degraded, failed to load, or sits on a broken dependency
      # gets none installed (formal/SyrusModel/EffectHealth.lean).
      def enabled_plugin_names
        names = Syrus::PluginRegistry.all_plugins.select(&:enabled?).map(&:name)
        health = Syrus::PluginRegistry.health(enabled_names: names)
        names.select { |name| health.healthy?(name) }.to_set
      end

      # A plugin that has never been switched on here wrote no rows, so its
      # `always` effects -- which exist to clean up rows that outlive being
      # disabled -- have nothing to clean up, and running them would load the
      # plugin's models for no reason. nil means "cannot tell", and installs
      # run rather than being suppressed.
      def ever_enabled_plugin_names
        Syrus::PluginRegistry.ever_enabled_plugin_names
      rescue StandardError
        nil
      end

      def apply!(current, active)
        ever_active = ever_enabled_plugin_names
        @scope&.dispose
        @scope = EffectScope.new(label: "installer")
        @applied_fingerprint = current
        @applied_revision += 1
        failed = false

        # A snapshot, because an install can define a new registration: a
        # KindRegistry constructed for the first time during an install adds
        # its own entry. Those are picked up by the next sync -- `define` nils
        # the applied fingerprint, so one is already guaranteed.
        @registrations.values.each do |registration|
          next unless install?(registration, active, ever_active)

          child = @scope.child(label: registration.label)
          begin
            registration.install.call(child)
          rescue StandardError => e
            Rails.logger.error("[Syrus::Installer] install #{registration.label.inspect} failed: #{e.class}: #{e.message}")
            failed = true
            child.dispose
          end
        end

        @applied_fingerprint = nil if failed
      end

      def install?(registration, active, ever_active)
        return true if registration.plugin.nil?

        case registration.requires
        when :ever_enabled then ever_active.nil? || ever_active.include?(registration.plugin)
        else active.include?(registration.plugin)
        end
      end
    end
  end
end
