require_relative "spec_world"

# Shared setup for an example group.
#
# `before_all { ... }` runs its block once, before the group's first example,
# inside a database transaction that is rolled back after the group's last
# example. Each example's own transaction (transactional fixtures) is a
# savepoint inside it, so every example sees the rows the block wrote, and an
# example's own writes -- updates to those rows included -- still roll back
# before the next example. The outer transaction is not joinable, so commit
# callbacks run for the block's writes exactly as they do in an example.
#
# `let_it_be(:name) { record }` is the usual way in: it builds the value in a
# before_all, and every example gets it found again from the database (one
# SELECT, on first use), so no example sees another's in-memory changes. Pass
# `refind: false` for a value that is not a record, or that no example
# changes. Inside before_all blocks a let_it_be value is the shared object
# itself, so one can build on another.
#
# Use it for scaffolding that many examples share and only read: a user, a
# repository, a Job record. The block runs before the per-example hooks
# (plugin record restore, Current, process caches) of the group's first
# example, so keep it to plain rows; anything an example must be able to
# change in memory belongs in a `let`.
module BeforeAll
  module_function

  def begin_transaction!
    writing_pools.each { |pool| pool.lease_connection.begin_transaction(joinable: false, _lazy: false) }
  end

  def rollback_transaction!
    writing_pools.reverse_each do |pool|
      connection = pool.lease_connection
      connection.rollback_transaction if connection.transaction_open?
    end
    # Every example clears its process caches before it starts
    # (spec/support/process_caches.rb), but the harness keeps the
    # plugin-record snapshot across the examples it vouches for
    # (spec/support/bundled_plugins.rb). One read while the group's rows were
    # visible may hold rows this rollback just undid.
    Syrus::SpecSupport::BundledPlugins.distrust_plugin_record_snapshot!
  end

  def writing_pools = ActiveRecord::Base.connection_handler.connection_pool_list(:writing)

  def refind(value)
    case value
    when ActiveRecord::Base then value.class.find(value.id)
    when Array then value.map { |item| refind(item) }
    else value
    end
  end

  module GroupMethods
    def before_all(&block)
      before(:context) do
        # Committed, as an example's is, so it is set before the transaction.
        Syrus::SpecSupport::BundledPlugins.establish_beta_mode_for(self.class.metadata)
        BeforeAll.begin_transaction!
        # Built outside any example, the records are built in the world an
        # example runs in (spec/support/spec_world.rb); its stubs need a mock
        # scope of their own here.
        RSpec::Mocks.with_temporary_scope do
          SpecWorld.enter(self, self.class.metadata)
          instance_exec(&block)
        ensure
          SpecWorld.leave(self, self.class.metadata)
        end
      end
      after(:context) { BeforeAll.rollback_transaction! }
    end

    def let_it_be(name, refind: true, &block)
      # One per declaration: a nested group's let_it_be of the same name is
      # its own value, not the outer group's copied into it.
      shared = :"@__let_it_be_#{name}_#{object_id}"
      before_all { public_send(name) }
      define_method(name) do
        # Built on first use, so one value can use another declared after it.
        instance_variable_set(shared, instance_exec(&block)) unless instance_variable_defined?(shared)
        value = instance_variable_get(shared)
        # Outside an example (a before_all block) the shared object itself.
        next value unless refind && ::RSpec.current_example

        found = (@__let_it_be_found ||= {})
        found.key?(name) ? found[name] : (found[name] = BeforeAll.refind(value))
      end
    end
  end
end

RSpec.configure do |config|
  config.extend BeforeAll::GroupMethods
end
