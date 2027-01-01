module Syrus
  module Plugin
    # Marker interface for plugin-contributed panels rendered inside an
    # existing core page.
    #
    # Admin pages, sidebar pages, and repo-page tabs all give a plugin a whole
    # page. A ui_slot gives it a section of one — the sccache card on the job
    # detail page, the test-run panel on the job detail page. Without this, a
    # feature that reads as part of a core page can only be extracted by
    # turning it into a separate tab, which changes the product to suit the
    # plugin boundary.
    #
    # Providers expose:
    #
    #   .ui_slots(slot:, context:) => [{ id:, component:, order:, cacheable: }]
    #
    # Panels in a `.tab` slot are rendered as extra tabs rather than inline
    # sections, so they also carry `label` (or `label_key`) and a `key`.
    #
    # `job.workflow.actions` is an action-row slot rather than a section: its
    # panels render inside every workflow card on the job page, and the card
    # passes the workflow it is drawing as a prop. Contributions belong in the
    # row of buttons beside the status pill, not as a block.
    #
    # `slot` is a name from Syrus::Plugin::UiSlot::SLOTS. `context` carries
    # whatever the host page has resolved (e.g. { repository:, user: } or
    # { job:, user: }), so a provider can decide per record whether to render.
    # Return [] to render nothing.
    # Dashboard panels default to cacheable. Set `cacheable: false` when props
    # contain counts or other values that must be rebuilt on every request.
    module UiSlot
      # Declared here rather than as free-form strings so a typo in a plugin
      # fails loudly instead of silently rendering nowhere.
      SLOTS = %w[
        dashboard.banner
        dashboard.jobs.notice
        repository.detail
        repository.settings
        profile.detail
        instance.detail
        settings.notifications
        job.detail
        job.detail.tab
        job.workflow.actions
      ].freeze

      def self.valid_slot?(slot) = SLOTS.include?(slot.to_s)
    end
  end
end
