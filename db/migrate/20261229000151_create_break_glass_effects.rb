class CreateBreakGlassEffects < ActiveRecord::Migration[8.1]
  def change
    create_table :break_glass_effects, if_not_exists: true do |t|
      t.references :run, null: false, foreign_key: false
      t.references :operator, null: false, foreign_key: false
      t.references :subject, polymorphic: true, null: false
      t.string :tool, null: false
      t.json :before_value, null: false
      t.json :after_value, null: false
      t.json :inverse, null: false
      t.timestamps
    end
  end
end
