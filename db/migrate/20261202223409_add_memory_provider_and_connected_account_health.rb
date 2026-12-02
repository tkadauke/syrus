class AddMemoryProviderAndConnectedAccountHealth < ActiveRecord::Migration[8.1]
  def up
    add_column :users, :memory_store_provider, :string unless column_exists?(:users, :memory_store_provider)
    add_column :connected_accounts_accounts, :last_success_at, :datetime unless column_exists?(:connected_accounts_accounts, :last_success_at)
    add_column :connected_accounts_accounts, :last_error_at, :datetime unless column_exists?(:connected_accounts_accounts, :last_error_at)
    add_column :connected_accounts_accounts, :last_error, :text unless column_exists?(:connected_accounts_accounts, :last_error)
  end

  def down
    remove_column :connected_accounts_accounts, :last_error if column_exists?(:connected_accounts_accounts, :last_error)
    remove_column :connected_accounts_accounts, :last_error_at if column_exists?(:connected_accounts_accounts, :last_error_at)
    remove_column :connected_accounts_accounts, :last_success_at if column_exists?(:connected_accounts_accounts, :last_success_at)
    remove_column :users, :memory_store_provider if column_exists?(:users, :memory_store_provider)
  end
end
