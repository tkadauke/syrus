class PreviewSession
  # Turns a request path into a clean relative path or raises Forbidden. Both
  # percent-encoded and raw traversal, NUL bytes and backslashes are rejected
  # rather than normalised away, so a hostile path is an explicit 403 instead of
  # a lookup that happens to miss.
  module PathJail
    module_function

    def normalize(request_path)
      raw = request_path.to_s
      decoded = Rack::Utils.unescape_path(raw)
      [ raw, decoded ].each do |candidate|
        raise Forbidden, "invalid path" if candidate.include?("\0") || candidate.include?("\\")
      end

      segments = decoded.split("/").reject(&:empty?)
      raise Forbidden, "path escapes the preview root" if segments.any? { |segment| segment == ".." }

      segments.reject { |segment| segment == "." }.join("/")
    end
  end
end
