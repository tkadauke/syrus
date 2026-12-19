require "mcp"

module SyrusBrowser
  class ResizeTool < BrowserTool
    tool_name "browser_resize"
    requires_input_lease!

    MAX_DIMENSION = EmulateTool::MAX_DIMENSION

    description "Resize the browser viewport to the given width and height in CSS pixels. Use this to test " \
                "responsive layouts at different screen sizes (e.g. desktop vs. mobile) within the same session."

    input_schema(
      type: "object",
      properties: {
        width:  { type: "integer", description: "Viewport width in CSS pixels." },
        height: { type: "integer", description: "Viewport height in CSS pixels." }
      },
      required: %w[width height]
    )

    proxies "browser_resize", width: "width", height: "height"

    class << self
      def call(server_context:, width: nil, height: nil, **)
        missing = %i[width height].select { |key| binding.local_variable_get(key).nil? }
        return error("browser_resize requires #{missing.join(', ')}") if missing.any?

        invalid = { width: width, height: height }.find do |_key, value|
          !value.is_a?(Integer) || value < 1 || value > MAX_DIMENSION
        end
        return error("#{invalid.first} must be an integer between 1 and #{MAX_DIMENSION}") if invalid

        super(server_context:, width:, height:)
      end
    end
  end
end
