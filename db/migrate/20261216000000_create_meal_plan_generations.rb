class CreateMealPlanGenerations < ActiveRecord::Migration[8.1]
  def change
    create_table :meal_plan_generations do |t|
      t.references :user, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.references :meal_plan, foreign_key: { on_delete: :nullify }
      t.uuid :request_key, null: false
      t.boolean :full_day_maintenance, null: false
      t.datetime :finished_at
      t.jsonb :failure
      t.timestamps
      t.index [ :user_id, :request_key ], unique: true
    end
  end
end
