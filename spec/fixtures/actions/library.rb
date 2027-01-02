module ActionLibrary
  extend Syrus::Host::PluginApi

  syrus_plugin "action_library" do
    default_enabled true
    disableable true
    experimental false
    requires_syrus nil
    provides action_provider: "ActionLibrary::Loans"
  end

  class Loans
    KEY = "loans"

    def self.discover(context)
      return {} unless context.user.admin?

      { "renew" => true, "return" => "Already returned", "hidden" => false }
    end

    def self.lookup(key, query, context)
      return [] unless context.user.admin? && key == "renew" && query == "book"

      (1..50).map { |id| { type: "book", id: id.to_s, revision: "1", label: "Book #{id}", private_note: "secret" } }
    end
  end
end
