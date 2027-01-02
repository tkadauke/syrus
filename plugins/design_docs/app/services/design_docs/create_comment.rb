module DesignDocs
  class CreateComment
    Result = Data.define(:design_doc, :anchor, :thread, :comment, :version)

    def self.call(...)
      new(...).call
    end

    def initialize(design_doc:, user:, attributes:, actor_kind: "user")
      @design_doc = design_doc
      @user = user
      @attributes = attributes
      @actor_kind = actor_kind.to_s.presence || "user"
    end

    def call
      # A guarded action may rescue validation failures inside its document lock.
      # Roll back the anchor and version before control returns to that caller.
      result = DesignDoc.transaction(requires_new: true) do
        # Match the document-then-thread lock order used by resolution. New
        # threads acquire the document lock in CreateAnchor after range checks.
        reply = attributes[:thread_id].present?
        design_doc.lock! if reply
        raise Pundit::NotAuthorizedError unless DesignDocPolicy.new(user, design_doc).suggest?

        if reply
          thread = design_doc.threads.lock.find(attributes[:thread_id])
          comment = thread.comments.create!(
            author_kind: actor_kind,
            author_user: actor_kind == "user" ? user : nil,
            agent_run: agent_run,
            body: attributes[:body]
          )

          Result.new(design_doc: design_doc, anchor: thread.anchor, thread: thread, comment: comment, version: nil)
        else
          anchor_result = CreateAnchor.call(
            design_doc: design_doc,
            user: user,
            attributes: anchor_attributes,
            actor_kind: actor_kind
          )
          thread = design_doc.threads.create!(anchor: anchor_result.anchor, opened_by_user: user)
          comment = thread.comments.create!(
            author_kind: actor_kind,
            author_user: actor_kind == "user" ? user : nil,
            agent_run: agent_run,
            body: attributes[:body]
          )

          Result.new(design_doc: design_doc.reload(lock: true), anchor: anchor_result.anchor, thread: thread, comment: comment, version: anchor_result.version)
        end
      end

      CommentBroadcaster.call(design_doc: result.design_doc, changed: [ "comments" ])
      result
    end

    private

    attr_reader :design_doc, :user, :attributes, :actor_kind

    def anchor_attributes
      attributes.slice(:start_offset, :end_offset, :selected_markdown, :selected_text, :anchor_kind)
        .merge(change_summary: "Add inline comment anchor")
    end

    def agent_run
      return nil if attributes[:design_doc_agent_run_id].blank?

      @agent_run ||= DesignDocs::DesignDocAgentRun.find(attributes[:design_doc_agent_run_id])
    end
  end
end
