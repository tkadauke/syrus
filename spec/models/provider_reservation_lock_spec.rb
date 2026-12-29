require "rails_helper"

RSpec.describe ProviderReservationLock do
  it "keeps exactly one mutex row per user" do
    user = Factories.user

    first = described_class.row_for(user)
    second = described_class.row_for(user)

    expect(second).to eq(first)
    expect(described_class.where(user_id: user.id).count).to eq(1)
  end

  it "is removed along with its user" do
    reflection = User.reflect_on_association(:provider_reservation_lock)

    expect(reflection.macro).to eq(:has_one)
    expect(reflection.options[:dependent]).to eq(:delete)
  end
end
