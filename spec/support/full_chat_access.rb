# Chat tools are gated by the canonical permission evaluator, so specs that
# exercise tool behavior (not the permission gate itself) opt in with
# `:full_chat_access` to start from the Full access profile for the chat owner.

# A grant through Permissions::Management writes one rule per capability
# descriptor (271 of them), each with its audit event and two audit lookups:
# about half a second and 1,090 queries, once per selector per account -- the
# largest single setup cost in the suite. What a grant writes for a selector
# differs between accounts only in the account's id and the time. So the first
# grant per selector and catalog in a process goes through
# Permissions::Management and is recorded, and every later one copies that
# record in two INSERTs. spec/syrus/spec_support/full_chat_access_spec.rb
# proves a copy writes what a real grant writes.
#
# The record is rendered to SQL once, with the values that differ between
# accounts left open: building the INSERTs through insert_all!, which casts
# and quotes every value of some five hundred rows, cost most of each copy.
module FullChatAccessTemplate
  PROFILE_KEY = "full_access@v1".freeze
  ACCOUNT_COLUMNS = %w[owner_user_id created_by_user_id updated_by_user_id].freeze
  TIME_COLUMNS = %w[created_at updated_at].freeze
  RULE_KEY_COLUMNS = %w[capability operation resource_type].freeze

  # What stands for the account and the time inside a rendered audit
  # snapshot, JSON quotes included.
  ACCOUNT_TOKEN = '"__full_chat_access_account__"'.freeze
  NOW_TOKEN = '"__full_chat_access_now__"'.freeze
  TOKENS = Regexp.union(ACCOUNT_TOKEN, NOW_TOKEN)

  Template = Data.define(:rules, :events, :rule_keys, :rule_insert, :event_insert)
  # An INSERT rendered once: each row's SQL values, with a Symbol where a copy
  # fills a value in.
  Insert = Data.define(:head, :rows, :tail)
  # A rendered value that holds tokens.
  Tokenized = Data.define(:sql)

  module_function

  def templates = (@templates ||= {})

  def apply!(account, selector, copy: true)
    management = Permissions::Management.new(account)
    plan = management.profile_plan(profile_key: PROFILE_KEY, subject_selector_type: selector)
    # A copy replaces nothing: an account that already holds rules for the
    # selector goes through the real path, which revokes them first.
    copyable = copy && plan.fetch(:revoked_rules).empty? && PermissionRule.connection.supports_insert_returning?
    key = signature(plan)
    return copy!(templates.fetch(key), account) if copyable && templates.key?(key)

    management.apply_profile!(plan:, actor: account)
    templates[key] = record(account, selector) if copyable
  end

  # What the grant depends on besides the account: the selector, its role, and
  # the descriptors the catalog offers that role with the policy the profile
  # gives each (plugins can add descriptors).
  def signature(plan)
    replacements = plan.fetch(:replacements).map do |replacement|
      descriptor = replacement.fetch(:descriptor)
      [ descriptor.capability, descriptor.operation, descriptor.resource_scope.type.to_s, replacement.fetch(:policy) ]
    end
    [ plan.fetch(:subject_selector_type), plan.fetch(:role), replacements ]
  end

  def record(account, selector)
    rules = PermissionRule.active.where(owner_user: account, subject_selector_type: selector).order(:id).to_a
    events = PermissionRuleAuditEvent.where(permission_rule_id: rules.map(&:id)).order(:id).map(&:attributes)
    rule_rows = rules.map { |rule| rule.attributes.except("id") }
    event_rows = events.map { |event| event.except("id") }
    # The snapshot is the rule's own attributes: the account and time go in
    # as tokens, filled in by each copy.
    tokenized_events = event_rows.map do |event|
      event.merge("snapshot" => event.fetch("snapshot").merge(
        ACCOUNT_COLUMNS.index_with(ACCOUNT_TOKEN.delete('"')), TIME_COLUMNS.index_with(NOW_TOKEN.delete('"'))
      ))
    end
    Template.new(
      rules: rule_rows,
      events: event_rows,
      rule_keys: rules.to_h { |rule| [ rule.id, rule.attributes.values_at(*RULE_KEY_COLUMNS) ] },
      rule_insert: render(PermissionRule, rule_rows, ACCOUNT_COLUMNS.index_with(:account).merge(TIME_COLUMNS.index_with(:now)),
        returning: [ "id", *RULE_KEY_COLUMNS ]),
      event_insert: render(PermissionRuleAuditEvent, tokenized_events,
        { "permission_rule_id" => :rule, "actor_user_id" => :account, "created_at" => :now })
    )
  end

  def copy!(template, account)
    now = Time.current
    filled = { account: account.id.to_s, now: quoted(PermissionRule, "created_at", now) }
    tokens = { ACCOUNT_TOKEN => account.id.to_s, NOW_TOKEN => now.as_json.to_json }

    connection = PermissionRule.connection
    rules_sql = fill(template.rule_insert, tokens) { |slot, _| filled.fetch(slot) }
    inserted = connection.exec_query(rules_sql, "PermissionRule Insert")
    ids = inserted.to_a.to_h { |row| [ row.values_at(*RULE_KEY_COLUMNS), row.fetch("id") ] }
    events_sql = fill(template.event_insert, tokens) do |slot, index|
      next filled.fetch(slot) unless slot == :rule

      ids.fetch(template.rule_keys.fetch(template.events[index].fetch("permission_rule_id"))).to_s
    end
    connection.exec_query(events_sql, "PermissionRuleAuditEvent Insert")
  end

  # Casts and quotes each value as insert_all! does, leaving the columns in
  # slots to the copy.
  def render(model, rows, slots, returning: nil)
    connection = model.connection
    columns = rows.first.keys
    values = rows.map do |row|
      columns.map do |column|
        next slots.fetch(column) if slots.key?(column)

        sql = quoted(model, column, row.fetch(column))
        sql.match?(TOKENS) ? Tokenized.new(sql) : sql
      end
    end
    names = ->(list) { list.map { |column| connection.quote_column_name(column) }.join(", ") }
    Insert.new(
      head: "INSERT INTO #{model.quoted_table_name} (#{names.(columns)}) VALUES ",
      rows: values,
      tail: returning ? " RETURNING #{names.(returning)}" : ""
    )
  end

  def quoted(model, column, value)
    type = model.type_for_attribute(column)
    model.connection.quote(ActiveModel::Type::SerializeCastValue.serialize(type, type.cast(value)))
  end

  def fill(insert, tokens)
    rows = insert.rows.each_with_index.map do |row, index|
      values = row.map do |value|
        case value
        when Symbol then yield(value, index)
        when Tokenized then value.sql.gsub(TOKENS, tokens)
        else value
        end
      end
      "(#{values.join(', ')})"
    end
    "#{insert.head}#{rows.join(', ')}#{insert.tail}"
  end
end

module FullChatAccessHelper
  DEFAULT_SELECTORS = %w[interactive_chat].freeze
  ALL_SELECTORS = %w[interactive_chat coding_chat local_chat].freeze

  # Each selector writes a rule per descriptor, so grant only what a spec
  # needs. Pass a selector array when one non-default chat surface is enough;
  # `:all` remains available for examples that cross surfaces.
  def grant_full_chat_access(account, selectors = DEFAULT_SELECTORS)
    selectors.each do |selector|
      next if PermissionRule.active.where(owner_user: account, subject_selector_type: selector).exists?

      FullChatAccessTemplate.apply!(account, selector)
    end
  end

  def full_chat_access_selectors(metadata)
    case metadata
    when :all then ALL_SELECTORS
    when Array then metadata.map(&:to_s)
    else DEFAULT_SELECTORS
    end
  end
end

RSpec.configure do |config|
  config.include FullChatAccessHelper

  # Specs also act as other users (repository members, admins); every chat
  # session created while the grant is active gets its owner the same profile.
  ChatSession.after_create do |session|
    selectors = Thread.current[:full_chat_access_selectors]
    next unless selectors && session.user

    Object.new.extend(FullChatAccessHelper).grant_full_chat_access(session.user, selectors)
  end

  config.after(:each, :full_chat_access) { Thread.current[:full_chat_access_selectors] = nil }

  config.before(:each, :full_chat_access) do |example|
    # Specs that reserve the first-user admin slot must create it before the owner.
    _bootstrap_admin if respond_to?(:_bootstrap_admin)
    selectors = full_chat_access_selectors(example.metadata[:full_chat_access])
    Thread.current[:full_chat_access_selectors] = selectors
    grant_full_chat_access(respond_to?(:user) ? user : chat_session.user, selectors)
  end
end
