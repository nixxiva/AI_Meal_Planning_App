class AddDailyWindowToRecipePhotoPilotBudgets < ActiveRecord::Migration[8.1]
  def change
    add_column :recipe_photo_pilot_budgets, :window_on, :date
    add_column :recipe_photo_pilot_budgets, :recipe_ids, :bigint, default: [], null: false, array: true

    reversible do |direction|
      direction.up do
        execute <<~SQL
          UPDATE recipe_photo_pilot_budgets
          SET window_on = (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::date
        SQL
      end
    end
  end
end
