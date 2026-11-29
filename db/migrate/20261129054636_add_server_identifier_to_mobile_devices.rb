class AddServerIdentifierToMobileDevices < ActiveRecord::Migration[8.1]
  def change
    add_column :mobile_devices, :server_identifier, :string, limit: 64 unless column_exists?(:mobile_devices, :server_identifier)
  end
end
