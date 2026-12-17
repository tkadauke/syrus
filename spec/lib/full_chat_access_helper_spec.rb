require "rails_helper"

RSpec.describe FullChatAccessHelper, type: :unit do
  subject(:helper) { Object.new.extend(described_class) }

  it "limits grants to explicitly requested chat selectors" do
    expect(helper.full_chat_access_selectors(%i[coding_chat local_chat])).to eq(%w[coding_chat local_chat])
  end

  it "keeps the default and all-surface shortcuts" do
    expect(helper.full_chat_access_selectors(true)).to eq(described_class::DEFAULT_SELECTORS)
    expect(helper.full_chat_access_selectors(:all)).to eq(described_class::ALL_SELECTORS)
  end
end
