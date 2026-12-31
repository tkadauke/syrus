# Provider availability reads a provider's latest evidence for a user, with
# or without an account. Without these indexes MySQL sorted every one of the
# user's evidence rows for the provider to keep the newest 50.
class AddProviderEvidenceRecentIndexes < ActiveRecord::Migration[8.1]
  INDEXES = {
    "idx_provider_evidence_account_recent" => [ :user_id, :provider, :account_id, :observed_at, :id ],
    "idx_provider_evidence_provider_recent" => [ :user_id, :provider, :observed_at, :id ]
  }.freeze

  def up
    INDEXES.each do |name, columns|
      add_index :provider_availability_evidences, columns, name: name unless index_exists?(:provider_availability_evidences, columns, name: name)
    end
  end

  def down
    INDEXES.each do |name, columns|
      remove_index :provider_availability_evidences, name: name if index_exists?(:provider_availability_evidences, columns, name: name)
    end
  end
end
