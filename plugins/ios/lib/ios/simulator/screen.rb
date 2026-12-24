require_relative "errors"

module Ios
  module Simulator
    # The screen's coordinate systems. idb takes taps in POINTS (the unit of the
    # accessibility frames); screenshots are in PIXELS, `scale` times larger.
    # Orientation follows the point size: a landscape device reports width >
    # height in both.
    Screen = Data.define(:width, :height, :scale, :pixel_width, :pixel_height) do
      PNG_SIGNATURE = "\x89PNG\r\n\x1a\n".b.freeze

      # Geometry from the accessibility tree's root frame (the application,
      # else the first element with a frame). +scale+ is a previously measured
      # device scale; +png+ (screenshot bytes) measures it afresh.
      def self.from_elements(elements, scale: nil, png: nil)
        frame = root_frame(elements) or
          raise InvalidOutput.new("the accessibility tree has no frame to derive the screen size from")
        pixels = png && png_dimensions(png)
        measured = pixels && frame[:width].positive? ? (pixels.first / frame[:width]).round(2) : nil
        new(width: frame[:width].to_f, height: frame[:height].to_f, scale: (measured || scale || 1.0).to_f,
            pixel_width: pixels&.first, pixel_height: pixels&.last)
      end

      def self.root_frame(elements)
        flat = []
        walk = ->(list) { list.each { |e| flat << e; walk.call(e.children) if e.children } }
        walk.call(Array(elements))
        framed = flat.select { |e| e.frame && e.frame[:width].to_f.positive? && e.frame[:height].to_f.positive? }
        (framed.find { |e| e.type.to_s.match?(/application/i) || e.role.to_s.match?(/application/i) } || framed.first)&.frame
      end

      # => [width, height] from a PNG's IHDR, or nil when it is not a PNG.
      def self.png_dimensions(bytes)
        data = bytes.to_s.b
        return nil unless data.bytesize >= 24 && data.byteslice(0, 8) == PNG_SIGNATURE

        width, height = data.byteslice(16, 8).unpack("NN")
        width.positive? && height.positive? ? [ width, height ] : nil
      end

      def orientation = width > height ? "landscape" : "portrait"

      # Clamps a point into the screen. => [x, y, clamped]
      def clamp(x, y)
        cx = x.clamp(0.0, [ width - 1, 0.0 ].max)
        cy = y.clamp(0.0, [ height - 1, 0.0 ].max)
        [ cx.round(2), cy.round(2), cx != x || cy != y ]
      end

      def from_normalized(nx, ny) = clamp(nx.clamp(0.0, 1.0) * width, ny.clamp(0.0, 1.0) * height).then { |x, y, c| [ x, y, c || nx != nx.clamp(0.0, 1.0) || ny != ny.clamp(0.0, 1.0) ] }
      def from_pixels(px, py) = clamp(px / scale, py / scale)

      def to_h
        { "width" => width, "height" => height, "unit" => "points", "scale" => scale, "orientation" => orientation,
          "pixel_width" => pixel_width, "pixel_height" => pixel_height }.compact
      end
    end
  end
end
