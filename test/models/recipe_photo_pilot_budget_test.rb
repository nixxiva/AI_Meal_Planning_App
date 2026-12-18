require "test_helper"

class RecipePhotoPilotBudgetTest < ActiveSupport::TestCase
  self.fixture_table_names = []
  self.use_transactional_tests = false

  test "the migration retains a spent legacy counter and stamps its UTC day" do
    require Rails.root.join("db/migrate/20261213000000_add_daily_window_to_recipe_photo_pilot_budgets")

    ActiveRecord::Base.with_connection do |connection|
      connection.transaction do
        migration = AddDailyWindowToRecipePhotoPilotBudgets.new
        migration.migrate(:down)
        connection.execute("INSERT INTO recipe_photo_pilot_budgets (id, attempts) VALUES (1, 3)")
        migration.migrate(:up)

        saved = connection.select_one("SELECT attempts, window_on FROM recipe_photo_pilot_budgets WHERE id = 1")
        utc_day = connection.select_value("SELECT (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::date")
        assert_equal 3, saved.fetch("attempts")
        assert_equal utc_day, saved.fetch("window_on")
        raise ActiveRecord::Rollback
      end
    end
  end
end
