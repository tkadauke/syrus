module Syrus
  # Publishes domain events to plugin subscribers.
  #
  # Core publishes from explicit call sites -- `Syrus::Events.publish(...)`
  # written where the decision is made -- rather than from model callbacks, so
  # the event list is greppable and reviewable rather than emergent.
  #
  # Delivery:
  #
  #   :async (default)  enqueued onto the subscribing plugin's home_queue. A
  #                     subscriber failure never fails the publisher.
  #   :inline           run synchronously inside the publishing call, for
  #                     subscribers that need something which will not survive
  #                     the turn -- a file in a workspace that is about to be
  #                     torn down, say. Still isolated: a raising subscriber is
  #                     logged, not propagated.
  module Events
    # Declared rather than free-form so a typo fails loudly at publish time
    # instead of silently reaching nobody, and so the catalog is discoverable.
    EVENTS = {
      "job.created"           => :async,
      # Fires on any persisted change, not just a state transition: a title or
      # body edit changes what a search index or summary should show, and
      # job.state_changed would miss it.
      "job.upserted"          => :async,
      "job.state_changed"     => :async,
      "job.closed"            => :async,
      # Runaway protection fails a Job without closing it, so an origin that
      # keeps a failure budget would never hear about it on job.closed.
      "job.runaway_stopped"   => :async,
      "job.approved"          => :async,
      "job.feedback_created"  => :async,
      "job.feedback_workflow_cancelled" => :async,
      "job.retry_requested"   => :async,
      "job.reopened"          => :async,
      "workflow.started"      => :async,
      "workflow.finished"     => :async,
      "run.finished"          => :async,
      "step.grader.completed" => :inline,
      "step.command.completed" => :inline,
      "epic.upserted"         => :async,
      "epic.created"          => :async,
      "plugin.enabled"        => :async,
      "scheduled_task.created" => :async,
      # Lets a plugin seed defaults for the installation's bootstrap admin
      # without core knowing what it is seeding.
      "user.created"          => :async,
      "repository.created"    => :async,
      "repository.archived"   => :async,
      "repository.destroyed"  => :async,
      "runtime_image.rebuild_requested" => :async,
      # A coworker base release was revoked. Inline: a severe revocation must
      # stop what runs on the base, and on images built from it, before the
      # operator's request returns (NY47).
      "coworker_base.revoked" => :inline
    }.freeze

    class UnknownEvent < StandardError; end

    module_function

    def known?(name) = event_catalog.key?(name.to_s)

    def delivery_for(name) = event_catalog.fetch(name.to_s)

    def event_catalog
      Syrus::PluginRegistry.registered_events.merge(EVENTS)
    end

    def publish(name, **payload)
      name = name.to_s
      raise UnknownEvent, "Unknown domain event: #{name.inspect}. Valid: #{event_catalog.keys.inspect}" unless known?(name)

      event = Syrus::DomainEvent.new(name: name, payload: payload)

      if delivery_for(name) == :inline
        deliver_inline(event)
      else
        deliver_async(event)
      end

      event
    end

    # [[provider, method_name], ...] for one event name.
    def subscribers_for(name)
      name = name.to_s

      Syrus::Plugin::Lifecycle.domain_subscribers.filter_map do |provider|
        method_name = subscriptions_for(provider)[name]
        next if method_name.blank?

        [ provider, method_name ]
      end
    end

    def subscriptions_for(provider)
      return {} unless provider.respond_to?(:subscriptions)

      result = Syrus::PluginInvocation.call(
        extension_point: :domain_subscriber, provider:, operation: :subscriptions, on_decline: {}
      ) { Array(provider.subscriptions).to_h.transform_keys(&:to_s) }
      Syrus::PluginInvocation.value(result)
    end

    def deliver_inline(event)
      subscribers_for(event.name).each do |provider, method_name|
        Syrus::PluginInvocation.call(extension_point: :domain_subscriber, provider:, operation: event.name, on_decline: nil) do
          provider.public_send(method_name, event)
        end
      end
    end

    def deliver_async(event)
      subscribers = subscribers_for(event.name)
      subscribers.each do |provider, _method_name|
        DomainEventJob.set(queue: queue_for(provider)).perform_later(event.name, event.payload.deep_stringify_keys, provider.to_s)
      rescue StandardError => e
        # Enqueue can fail when the queue backend is unavailable (asset
        # precompile, a partially migrated database). An observer missing an
        # event must not take down the thing being observed.
        Rails.logger.error("[Syrus::Events] could not enqueue #{event.name} for #{provider}: #{e.class}: #{e.message}")
      end
    rescue StandardError => e
      # Family registries may be temporarily unavailable while plugin state is
      # being rebuilt. Observational delivery must never fail the publisher.
      Rails.logger.error("[Syrus::Events] could not resolve subscribers for #{event.name}: #{e.class}: #{e.message}")
    end

    # A home queue is registration data, so read the registered manifest.
    # all_plugins worked out every plugin's enabled state, once for each
    # subscriber, to answer a question enablement has no part in.
    def queue_for(provider)
      plugin_name = Syrus::PluginRegistry.plugin_name_for(provider)
      home = Syrus::PluginRegistry.registered_manifest(plugin_name)&.home_queue if plugin_name
      home.nil? || home == :default ? DomainEventJob.queue_name : home.to_s
    end
  end
end
