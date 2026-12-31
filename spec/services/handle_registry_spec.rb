require "rails_helper"

RSpec.describe HandleRegistry do
  it "claims, renames, and releases a handle" do
    owner = Factories.user
    described_class.release!(owner: owner)

    expect(described_class.claim!(handle: "new_name", owner: owner).handle).to eq("new_name")
    expect(described_class.rename!(owner: owner, handle: "renamed").handle).to eq("renamed")
    expect { described_class.release!(owner: owner) }.to change(Handle, :count).by(-1)
  end

  it "rejects reserved handles" do
    Handle.find_or_create_by!(handle: "syrus")
    owner = Factories.user
    described_class.release!(owner: owner)

    expect {
      described_class.claim!(handle: "SYRUS", owner: owner)
    }.to raise_error(ActiveRecord::RecordInvalid) { |error| expect(error.record.errors.of_kind?(:handle, :taken)).to be(true) }
  end

  it "retires an owner's handle so neither users nor coworkers can claim it" do
    former_owner = Factories.user
    retired = former_owner.handle
    described_class.retire!(owner: former_owner)

    expect(Handle.find_by!(handle: retired)).to be_reserved
    expect { described_class.claim!(handle: retired, owner: Factories.user) }
      .to raise_error(ActiveRecord::RecordInvalid) { |error| expect(error.record.errors.of_kind?(:handle, :taken)).to be(true) }
  end

  it "does not release a handle that was retired while release waited for its row lock" do
    owner = Factories.user
    record = owner.handle_record
    allow(record).to receive(:with_lock) do |&block|
      record.update_columns(owner_type: nil, owner_id: nil)
      block.call
    end
    allow(Handle).to receive(:find_by).and_call_original
    allow(Handle).to receive(:find_by).with(owner: owner).and_return(record)

    described_class.release!(owner: owner)

    expect(Handle.find(record.id)).to be_reserved
  end

  it "does not rename a handle that was retired while rename waited for its row lock" do
    owner = Factories.user
    record = owner.handle_record
    retired_handle = record.handle
    allow(record).to receive(:with_lock) do |&block|
      record.update_columns(owner_type: nil, owner_id: nil)
      block.call
    end
    allow(Handle).to receive(:find_by!).and_call_original
    allow(Handle).to receive(:find_by!).with(owner: owner).and_return(record)

    expect { described_class.rename!(owner: owner, handle: "reissued") }
      .to raise_error(ActiveRecord::RecordNotFound)
    expect(Handle.find(record.id)).to have_attributes(handle: retired_handle, owner: nil)
  end

  it "adds a numeric suffix when the generated handle is already claimed" do
    first = Factories.user(email_address: "same@example.com")
    second = Factories.user(email_address: "same@elsewhere.example")

    expect(first.handle).to eq("same")
    expect(second.handle).to eq("same-2")
  end

  it "reports exhaustion instead of constructing a suffix longer than a handle" do
    stub_const("HandleRegistry::MAX_GENERATED_SUFFIX", 2)
    Handle.find_or_create_by!(handle: "taken")
    Handle.find_or_create_by!(handle: "taken-2")
    owner = Factories.user
    described_class.release!(owner: owner)

    expect { described_class.claim_generated!(owner: owner, source: "taken") }
      .to raise_error(HandleRegistry::GenerationExhausted)
  end

  it "recovers when another claim wins after validation" do
    owner = Factories.user
    described_class.release!(owner: owner)
    calls = 0
    allow(Handle).to receive(:create!).and_wrap_original do |method, **attributes|
      calls += 1
      raise ActiveRecord::RecordNotUnique if calls == 1

      method.call(**attributes)
    end

    expect(described_class.claim_generated!(owner: owner, source: "racer").handle).to eq("racer-2")
  end

  it "returns the winning handle when the same owner is claimed concurrently" do
    owner = Factories.user
    described_class.release!(owner: owner)
    original_create = Handle.method(:create!)
    allow(Handle).to receive(:create!) do |**attributes|
      original_create.call(handle: "winner", owner: owner)
      raise ActiveRecord::RecordNotUnique
    end

    expect(described_class.claim_generated!(owner: owner, source: "racer").handle).to eq("winner")
    expect(Handle.where(owner: owner).sole.handle).to eq("winner")
  end

  it "returns an owner's existing handle when generation is retried" do
    owner = Factories.user

    expect(described_class.claim_generated!(owner: owner)).to eq(owner.handle_record)
    expect(Handle.where(owner: owner).count).to eq(1)
  end
end
