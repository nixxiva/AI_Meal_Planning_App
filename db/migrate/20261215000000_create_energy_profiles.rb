class CreateEnergyProfiles < ActiveRecord::Migration[8.1]
  def change
    create_table :energy_profiles do |t|
      t.references :user, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.text :encrypted_measurements, null: false
      t.datetime :confirmed_at, null: false
      t.timestamps
    end
  end
end
