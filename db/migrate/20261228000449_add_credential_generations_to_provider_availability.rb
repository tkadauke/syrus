class AddCredentialGenerationsToProviderAvailability < ActiveRecord::Migration[8.1]
  def up
    add_column :provider_accounts, :credential_generation, :integer, default: 1, null: false unless column_exists?(:provider_accounts, :credential_generation)
    add_column :provider_accounts, :recovered_credential_generation, :integer, default: 0, null: false unless column_exists?(:provider_accounts, :recovered_credential_generation)
    add_column :runs, :provider_credential_generation, :integer unless column_exists?(:runs, :provider_credential_generation)
    add_column :provider_availability_evidences, :credential_generation, :integer unless column_exists?(:provider_availability_evidences, :credential_generation)
  end

  def down
    remove_column :provider_availability_evidences, :credential_generation if column_exists?(:provider_availability_evidences, :credential_generation)
    remove_column :runs, :provider_credential_generation if column_exists?(:runs, :provider_credential_generation)
    remove_column :provider_accounts, :recovered_credential_generation if column_exists?(:provider_accounts, :recovered_credential_generation)
    remove_column :provider_accounts, :credential_generation if column_exists?(:provider_accounts, :credential_generation)
  end
end
