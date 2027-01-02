module Whiteboard
  module CanvasActions
    KEY = "canvas"
    COMMANDS = %w[snapshot rename export fit zoomIn zoomOut undo redo duplicate delete clear].index_with(true).freeze

    def self.discover(context)
      focus = context.focus
      return {} unless focus && focus[:type] == "whiteboard"
      return {} unless context.user.accessible_chat_sessions.active.exists?(id: focus[:id])

      return COMMANDS if context.user.chat_participants.exists?(chat_session_id: focus[:id])

      COMMANDS.slice("export", "fit", "zoomIn", "zoomOut")
    end

    def self.lookup(key, query, context)
      return [] unless key == "export" && discover(context).any?

      %w[PNG SVG].select { |format| format.include?(query.strip.upcase) }.map do |format|
        { type: "format", id: format, label: format, revision: context.focus[:revision] }
      end
    end
  end
end
