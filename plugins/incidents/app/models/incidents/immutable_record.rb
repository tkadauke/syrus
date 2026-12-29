module Incidents
  class ImmutableRecord < Syrus::Host::Record
    self.abstract_class = true

    def readonly? = persisted? || super

    # These writes bypass Active Record's normal readonly checks.
    def delete = raise(ActiveRecord::ReadOnlyRecord)
    def increment!(...) = raise(ActiveRecord::ReadOnlyRecord)
  end
end
