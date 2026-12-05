class CreateRecipePhotos < ActiveRecord::Migration[8.1]
  def change
    create_table :recipe_photos do |t|
      t.references :recipe, null: false, foreign_key: true, index: { unique: true }
      t.uuid :request_key, null: false, index: { unique: true }
      t.jsonb :recipe_snapshot, null: false
      t.integer :status, default: 0, null: false
      t.datetime :last_enqueued_at
      t.datetime :dispatched_at
      t.timestamps

      t.index [ :status, :last_enqueued_at ]
      t.index [ :status, :dispatched_at ]
      t.check_constraint "status BETWEEN 0 AND 3", name: "recipe_photos_known_status"
    end

    create_table :recipe_photo_pilot_budgets do |t|
      t.integer :attempts, default: 0, null: false
      t.check_constraint "id = 1 AND attempts >= 0", name: "recipe_photo_pilot_budget_singleton"
    end
  end
end
