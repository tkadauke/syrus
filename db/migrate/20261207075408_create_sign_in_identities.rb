class CreateSignInIdentities < ActiveRecord::Migration[8.1]
  def change
    create_table :sign_in_identities, if_not_exists: true do |t|
      t.references :user, null: false, foreign_key: false
      t.string :provider, null: false
      t.string :subject, null: false
      t.string :email
      t.string :name
      t.json :groups

      t.timestamps
      t.index %i[provider subject], unique: true
    end
  end
end
