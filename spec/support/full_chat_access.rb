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
module FullChatAccessTemplate
  PROFILE_KEY = "full_access@v1".freeze
  ACCOUNT_COLUMNS = %w[owner_user_id created_by_user_id updated_by_user_id].freeze
  TIME_COLUMNS = %w[created_at updated_at].freeze
  RULE_KEY_COLUMNS = %w[capability operation resource_type].freeze

  Template = Data.define(:rules, :events, :rule_keys)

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
    Template.new(
      rules: rules.map { |rule| rule.attributes.except("id") },
      events: events.map { |event| event.except("id") },
      rule_keys: rules.to_h { |rule| [ rule.id, rule.attributes.values_at(*RULE_KEY_COLUMNS) ] }
    )
  end

  def copy!(template, account)
    now = Time.current
    account_values = ACCOUNT_COLUMNS.index_with(account.id)
    rules = template.rules.map { |attributes| attributes.merge(account_values, TIME_COLUMNS.index_with(now)) }
    inserted = PermissionRule.insert_all!(rules, returning: [ "id", *RULE_KEY_COLUMNS ])
    ids = inserted.to_a.to_h { |row| [ row.values_at(*RULE_KEY_COLUMNS), row.fetch("id") ] }
    events = template.events.map do |event|
      snapshot = event.fetch("snapshot").merge(account_values, TIME_COLUMNS.index_with(now.as_json))
      event.merge(
        "permission_rule_id" => ids.fetch(template.rule_keys.fetch(event.fetch("permission_rule_id"))),
        "actor_user_id" => account.id, "created_at" => now, "snapshot" => snapshot
      )
    end
    PermissionRuleAuditEvent.insert_all!(events)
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
