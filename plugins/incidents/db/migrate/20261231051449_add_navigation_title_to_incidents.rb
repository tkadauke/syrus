class AddNavigationTitleToIncidents < ActiveRecord::Migration[8.1]
  class Row < Syrus::Host::Record
    self.table_name = "incidents"
  end

  def up
    unless column_exists?(:incidents, :navigation_title)
      # Ruby already folds case. Keep distinct accents distinct when ranking.
      options = connection.adapter_name == "Mysql2" ? { collation: "utf8mb4_bin" } : {}
      add_column :incidents, :navigation_title, :text, **options
    end

    Row.reset_column_information
    Row.where(navigation_title: nil).select(:id, :title).find_each do |row|
      row.update_columns(navigation_title: Incidents::SharedText.navigation_title(row.title))
    end
  end

  def down
    remove_column :incidents, :navigation_title if column_exists?(:incidents, :navigation_title)
  end
end
