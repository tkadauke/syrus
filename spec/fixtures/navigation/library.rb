module Library
  extend Syrus::Host::PluginApi

  syrus_plugin "library" do
    default_enabled true
    disableable true
    experimental false
    requires_syrus nil
    provides sidebar_pages: "Library::Pages", navigation_provider: "Library::Books"
    slug_type prefix: "BOOK", display_label: "Book", resolver: "Library::Books", client_path: "/books/:id"
  end

  module Pages
    def self.sidebar_pages
      [ { id: "books", label: "Books", path: "/books", paths: [ "/books", "/books/:id", "/books/shelf" ],
          component: "library/Books", navigation: { aliasKeys: [ "library:reading" ],
            children: [ { id: "shelf", path: "/books/shelf", labelKey: "library:shelf" } ] } } ]
    end
  end

  class Books
    def self.search_type = "book"
    def self.row_id_key = :book_id

    def self.available?(user) = user.admin?

    def self.navigation
      { key: "books", owns: %w[slug:BOOK entity:library.book], routes: [ "/books/:id" ],
        minQueryLength: 2, pattern: "^[A-Za-z]", tab: { labelKey: "library:books", order: 5 } }
    end

    def self.record_for(id, user:)
      id if user.admin? && [ 1, 2 ].include?(id)
    end

    def self.web_path(id) = "/books/#{id}"

    def self.search(query, context)
      return [] unless query.start_with?("book")

      resolve(%w[slug:BOOK:1 slug:BOOK:2], context)
    end

    def self.resolve(ids, context)
      return [] unless context.user.admin?

      ids.filter_map do |key|
        id = Integer(key.split(":").last, exception: false)
        next unless record_for(id, user: context.user)

        { id: key, category: "library.books", title: "Book #{id}", url: web_path(id), slug: "BOOK-#{id}" }
      end
    end
  end
end
