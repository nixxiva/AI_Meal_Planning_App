class CreatePilotMailWindows < ActiveRecord::Migration[8.1]
  def change
    create_table :pilot_mail_windows, id: :string do |table|
      table.integer :attempts, null: false
      table.datetime :expires_at, null: false
      table.index :expires_at
      table.check_constraint "attempts > 0", name: "pilot_mail_windows_positive_attempts"
    end
  end
end
