module Monitors
  # Parses the shared FilterBar query tree (`?q=`) and compiles it against the
  # :monitor filter subject. The monitors list is a short, fixed set per
  # instance and does not use SmartFolder persistence: the state chip already
  # answers "show me what is failing", and a saved folder would only duplicate
  # that single click. The list therefore has no smart-folder endpoints.
  class Filter
    include Syrus::Host::Filters::BaseFilter

    SUBJECT = :monitor

    def self.from_params(params, user: nil)
      tree = Syrus::Host::Filters::QueryParam.decode(params[Syrus::Host::Filters::QueryParam::PARAM_NAME])
      new(tree || Syrus::Host::Filters::Ast.serialize(Syrus::Host::Filters::Ast::EMPTY), user: user)
    end

    def self.schema(user: nil) = Syrus::Host::Filters::Schema.for(subject: SUBJECT, user: user)

    def initialize(tree, user: nil)
      @ast = Syrus::Host::Filters::Ast.parse(tree)
      @user = user
    end

    def apply(scope)
      Syrus::Host::Filters::Compiler.call(@ast, scope: scope, user: @user, subject: SUBJECT)
    end

    def empty? = @ast == Syrus::Host::Filters::Ast::EMPTY
  end
end
