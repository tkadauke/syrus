# A group that turns transactional tests off commits what its examples write,
# and its own after hooks remove only what they know of: WorkUnits and
# WorkIntents outlive a destroyed Workflow by design, and purge operations,
# state transitions and audit rows stay behind too. A later file that reads a
# whole table -- an export of every WorkUnit, say -- then sees them, depending
# on the order the files ran in. So every row such a group inserts is deleted
# once the group is done. A row it updated, or deleted, is still its own after
# hooks' to put back.
module Syrus
  module SpecSupport
    module NonTransactionalCleanup
      # Registry rows the harness creates on demand and keeps reading by
      # identity; they are not anything a spec built.
      KEPT_TABLES = %w[schema_migrations ar_internal_metadata app_settings plugin_records agentic_step_kinds].freeze

      @marks = {}.compare_by_identity

      class << self
        def needed?(group)
          group.descendants.any? { |member| member.respond_to?(:use_transactional_tests) && !member.use_transactional_tests }
        end

        def mark!(group)
          @marks[group] = marks
        end

        def clean!(group)
          before = @marks.delete(group)
          delete_since!(before) if before
        end

        # Each table's highest row key, in one statement.
        def marks(connection = ActiveRecord::Base.connection)
          keys = row_keys(connection)
          return {} if keys.empty?

          sql = keys.map do |table, key|
            "SELECT #{connection.quote(table)}, MAX(#{key}) FROM #{connection.quote_table_name(table)}"
          end.join(" UNION ALL ")
          connection.select_rows(sql).to_h { |table, max| [ table, max.to_i ] }
        end

        # Deletes the rows inserted past the marks; returns the tables cleaned.
        def delete_since!(before, connection = ActiveRecord::Base.connection)
          grown = marks(connection).select { |table, max| max > before.fetch(table, 0) }.keys
          return [] if grown.empty?

          keys = row_keys(connection)
          connection.disable_referential_integrity do
            grown.each do |table|
              connection.delete(
                "DELETE FROM #{connection.quote_table_name(table)} WHERE #{keys.fetch(table)} > #{before.fetch(table, 0).to_i}"
              )
            end
          end
          grown
        end

        private

        # SQLite numbers every row; elsewhere only tables keyed by id count.
        def row_keys(connection)
          sqlite = connection.adapter_name.match?(/sqlite/i)
          (connection.tables - KEPT_TABLES).filter_map do |table|
            if sqlite
              [ table, "rowid" ]
            elsif connection.columns(table).any? { |column| column.name == "id" }
              [ table, connection.quote_column_name("id") ]
            end
          end.to_h
        end
      end
    end
  end
end

RSpec.configure do |config|
  config.before(:context) do
    group = self.class
    next unless group.top_level? && Syrus::SpecSupport::NonTransactionalCleanup.needed?(group)

    Syrus::SpecSupport::NonTransactionalCleanup.mark!(group)
  end

  config.after(:context) do
    Syrus::SpecSupport::NonTransactionalCleanup.clean!(self.class) if self.class.top_level?
  end
end
