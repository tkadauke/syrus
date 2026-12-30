class AddMaxConcurrentRunsToProviderAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :provider_accounts, :max_concurrent_runs, :integer unless column_exists?(:provider_accounts, :max_concurrent_runs)
  end
end
