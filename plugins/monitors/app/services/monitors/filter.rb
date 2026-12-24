module Monitors
  # Parses the shared FilterBar query tree (`?q=`) and compiles it against the
  # :monitors Filters subject.
  #
  # The monitors list deliberately has no SmartFolder persistence. Monitors are
  # a small, instance-wide set that administrators manage, so there is no
  # unbounded list to carve saved views from, and the state and name chips are
  # cheap to re-enter. Saved views would add a per-user store for little gain;
  # revisit if the set of monitors outgrows a single page.
  class Filter
    include Syrus::Host::Filters::BaseFilter

    SUBJECT = :monitors

    def self.from_params(params, user: nil)
      tree = Syrus::Host::Filters::QueryParam.decode(params[Syrus::Host::Filters::QueryParam::PARAM_NAME])
      new(tree || Syrus::Host::Filters::Ast.serialize(Syrus::Host::Filters::Ast::EMPTY), user: user)
    end

    def self.schema(user: nil) = Syrus::Host::Filters::Schema.for(subject: SUBJECT, user: user)

    def initialize(tree, user: nil)
      @ast = Syrus::Host::Filters::Ast.parse(tree)
      @user = user
    end

    def apply(scope) = Syrus::Host::Filters::Compiler.call(@ast, scope: scope, user: @user, subject: SUBJECT)

    def empty? = @ast == Syrus::Host::Filters::Ast::EMPTY
  end
end
