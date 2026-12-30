module DesignDocEvents
  # Observe the host event boundary, including whether the write transaction
  # is still open when the plugin emits the event.
  def capture_doc_events(doc)
    events = []
    depth = ActiveRecord::Base.connection.open_transactions
    allow(AppEvents).to receive(:broadcast).and_wrap_original do |original, **event|
      if event.values_at(:type, :resource, :id) == [ "design_doc.updated", "design_doc", doc.id ]
        events << event.merge(in_write_transaction: ActiveRecord::Base.connection.open_transactions > depth)
      end
      original.call(**event)
    end
    events
  end
end
