# frozen_string_literal: true

require "prism"

class SchemaCoverage
  # Inspect forward declarations without executing historical migrations or
  # assuming their foreign keys survived the application's suppression policy.
  class Migrations < Prism::Visitor
    attr_reader :sources, :references

    def initialize
      @sources = Hash.new { |hash, table| hash[table] = [] }
      @references = Hash.new { |hash, table| hash[table] = [] }
    end

    def scan(paths)
      paths.sort_by { |path| [ File.basename(path), path ] }.each do |path|
        @path = path
        @renames = {}
        result = Prism.parse_file(path)
        raise "Cannot parse #{path}" unless result.success?
        visit(result.value)
      end
      self
    end

    # Several plugins moved a complete set of tables with RENAMES.each.
    def visit_constant_write_node(node)
      if node.name == :RENAMES
        value = node.value
        value = value.receiver if value.is_a?(Prism::CallNode) && value.name == :freeze
        @renames = value.elements.to_h { |pair| [ pair.key.unescaped, pair.value.unescaped ] }
      end
      super
    end

    def visit_def_node(node)
      super unless node.name == :down
    end

    def visit_call_node(node)
      args = node.arguments&.arguments || []
      first, second = args.map { |arg| arg.unescaped if arg.respond_to?(:unescaped) }
      if node.name == :create_table
        raise "Dynamic table in #{@path}" unless first
        sources[first] << @path
        @table = first
        super
        @table = nil
        return
      end
      if node.name == :rename_table
        if first && second
          rename(first, second)
        elsif @renames.any?
          @renames.each { |from, to| rename(from, to) }
        else
          raise "Dynamic rename in #{@path}"
        end
      elsif node.name == :drop_table && first
        sources.delete(first)
        references.delete(first)
      elsif %i[references belongs_to].include?(node.name) && @table && first
        reference(@table, first, args)
      elsif node.name == :add_reference && first && second
        reference(first, second, args)
      elsif node.name == :add_foreign_key && first && second
        sources[first] << @path
        column = option(args, "column")&.unescaped || "#{second.singularize}_id"
        references[first] << [ column, second, option(args, "primary_key")&.unescaped || "id", @path ]
      elsif %i[add_column add_index change_table add_check_constraint].include?(node.name) && first
        sources[first] << @path
      end
      super
    end

    private

    def rename(from, to)
      sources[to].concat(sources.delete(from) || []) << @path
      references[to].concat(references.delete(from) || [])
      references.each_value do |list|
        list.each { |reference| reference[1] = to if reference[1] == from }
      end
    end

    def option(args, key)
      args.grep(Prism::KeywordHashNode).flat_map(&:elements).find { |pair| pair.key.slice == "#{key}:" }&.value
    end

    def reference(table, name, args)
      sources[table] << @path
      fk = option(args, "foreign_key")
      target = name.pluralize if fk.is_a?(Prism::TrueNode)
      target = fk.elements.find { |pair| pair.key.slice == "to_table:" }&.value&.unescaped if fk.is_a?(Prism::HashNode)
      references[table] << [ "#{name}_id", target, "id", @path ]
    end
  end
end
