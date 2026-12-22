class PreviewSession
  module ContentSource
    # A jailed, read-only view of one immutable bundle. #read takes a clean
    # relative path (see PathJail) and returns a File or nil.
    class Base
      File = Struct.new(:content_type, :body, keyword_init: true)

      def read(_relative_path) = raise(NotImplementedError)
    end
  end
end
