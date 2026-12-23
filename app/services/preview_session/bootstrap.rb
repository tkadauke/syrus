class PreviewSession
  # The capability shim injected ahead of preview code in interactive sessions.
  # See bootstrap.js: it only ever *asks*; every decision is made and enforced
  # outside the page.
  module Bootstrap
    SCRIPT_PATH = Rails.root.join("app/services/preview_session/bootstrap.js").freeze
    HEAD_OPEN = /<head(?:\s[^>]*)?>/i
    DOCTYPE = /\A\s*<!doctype[^>]*>/i

    module_function

    def script
      @script ||= File.read(SCRIPT_PATH).freeze
    end

    def tag = "<script data-syrus-preview-bootstrap>#{script.gsub('</', '<\/')}</script>".freeze

    # Puts the script before everything the preview ships. If the markup is too
    # odd to find a safe spot (the tag lands inside a comment, say) the shim
    # simply does not run, which only costs the page its ability to ask.
    def inject(html)
      html = html.to_s
      return html.sub(HEAD_OPEN) { |match| "#{match}#{tag}" } if html.match?(HEAD_OPEN)
      return html.sub(DOCTYPE) { |match| "#{match}#{tag}" } if html.match?(DOCTYPE)

      "#{tag}#{html}"
    end
  end
end
