require "rails_helper"

# The full chat access template (spec/support/full_chat_access.rb) is only
# sound while a copy writes exactly what a grant through
# Permissions::Management writes. Compare the two for every chat selector.
RSpec.describe FullChatAccessTemplate do
  account_columns = described_class::ACCOUNT_COLUMNS
  time_columns = described_class::TIME_COLUMNS

  def rows_for(account, selector)
    rules = PermissionRule.active.where(owner_user: account, subject_selector_type: selector).to_a
    events = PermissionRuleAuditEvent.where(permission_rule_id: rules.map(&:id)).group_by(&:permission_rule_id)
    rules.map do |rule|
      [ rule, events.fetch(rule.id) ]
    end.sort_by { |rule, _| rule.attributes.values_at(*described_class::RULE_KEY_COLUMNS).map(&:to_s) }
  end

  def comparable(account, selector)
    rows_for(account, selector).map do |rule, events|
      {
        "rule" => rule.attributes.except("id", *described_class::ACCOUNT_COLUMNS, *described_class::TIME_COLUMNS),
        "events" => events.map do |event|
          event.attributes.except("id", "permission_rule_id", "actor_user_id", "created_at")
            .merge("snapshot" => event.snapshot.except(*described_class::ACCOUNT_COLUMNS, *described_class::TIME_COLUMNS))
        end
      }
    end
  end

  FullChatAccessHelper::ALL_SELECTORS.each do |selector|
    it "copies a #{selector} grant exactly as Permissions::Management writes one" do
      described_class.apply!(Factories.user, selector) # records a template, or copies an earlier one
      copied = Factories.user
      described_class.apply!(copied, selector)
      real = Factories.user
      described_class.apply!(real, selector, copy: false)

      expect(comparable(copied, selector)).to eq(comparable(real, selector))
      expect(comparable(copied, selector).size).to eq(rows_for(real, selector).size).and be > 100

      rows_for(copied, selector).each do |rule, events|
        expect(rule).to be_valid
        expect(rule.attributes.values_at(*account_columns)).to all(eq(copied.id))
        event = events.sole
        expect(event.actor_user_id).to eq(copied.id)
        expect(event.snapshot.values_at(*account_columns)).to all(eq(copied.id))
        time_columns.each { |column| expect(Time.zone.parse(event.snapshot.fetch(column))).to be_within(1.second).of(rule.public_send(column)) }
      end
    end
  end

  it "keys every rule of a grant uniquely, as the copy's id mapping needs" do
    account = Factories.user
    described_class.apply!(account, "interactive_chat", copy: false)
    keys = rows_for(account, "interactive_chat").map { |rule, _| rule.attributes.values_at(*described_class::RULE_KEY_COLUMNS) }

    expect(keys.uniq.size).to eq(keys.size)
  end
end
