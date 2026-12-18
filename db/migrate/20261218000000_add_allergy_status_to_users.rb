class AddAllergyStatusToUsers < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :allergy_status, :string, null: false, default: "unanswered"
    add_check_constraint :users, "allergy_status IN ('unanswered', 'none', 'listed', 'needs_review')",
      name: "users_allergy_status"
  end
end
