module AuthorizationContinuations
  class RunOrigin < Origin
    def self.accepts?(origin) = origin.is_a?(Run)

    def resumable?
      origin.running? && origin.step&.running? && origin.workflow&.running?
    end

    RESPONSE_KEY = "_run_authorization_response".freeze

    # Stage the response on its own locked row. A failed enqueue leaves the
    # original Run untouched, and a retry replaces only this response.
    def deliver!(payload, request:)
      request.update!(checkpoint_payload: request.checkpoint_payload.merge(RESPONSE_KEY => payload.except("checkpoint")))
    end

    # One fresh turn receives every ready result for this Run. Competing queue
    # deliveries serialize here and cannot consume the same checkpoint twice.
    def self.claim!(run)
      run.with_lock do
        next false unless run.running?

        requests = run.authorization_requests.where(checkpoint_state: "resuming")
          .preload(:user, :subject, :origin).order(:id).lock.to_a
        next false if requests.empty?

        prompts = requests.filter_map do |request|
          checkpoint = request.checkpoint_payload.except(RESPONSE_KEY)
          response = request.checkpoint_payload[RESPONSE_KEY]
          # Before per-request staging the shared Run prompt held only the
          # last response. Recover an approval solely from this call's result.
          continuation = if response
            response.merge("checkpoint" => checkpoint)
          elsif (request.confirming? || request.confirmed?) && request.payload["tool_result"].present?
            Payload.approved(checkpoint:, tool_result: request.payload["tool_result"])
          end
          unless continuation
            request.update!(checkpoint_state: "resume_failed", last_resume_error: "missing_authorization_response")
            next
          end

          # The ordered locking read already checked the transition guard.
          # Save once so the checkpoint audit and the prompt commit together.
          request.update!(checkpoint_state: "resumed", resumed_at: Time.current,
            last_resume_error: nil, checkpoint_payload: checkpoint)
          Prompts::AuthorizationContinuation.new(continuation).to_s
        end
        next false if prompts.empty?

        run.update!(prompt: prompts.join("\n\n"), parent_session_id: Steps::Base::DISABLE_AGENT_RESUME)
        true
      end
    end

    def dispatch!
      RunJob.set(
        queue: RunQueueResolver.resolve(run: origin).queue_name,
        priority: origin.solid_queue_priority
      ).perform_later(origin.id)
    end

    # RunJob claims the resuming checkpoint immediately before invoking the
    # provider. Leaving it in `resuming` until then makes duplicate queue
    # deliveries distinguishable from the one continuation delivery.
    def complete_on_delivery? = false
  end
end
