require "test_helper"

class RecipePhotoPilotBudgetTest < ActiveSupport::TestCase
  self.fixture_table_names = []
  self.use_transactional_tests = false

  setup do
    assert_nil RecipePhoto::PilotBudget.find_by(id: 1)
    @clean_budget = true
  end

  teardown do
    RecipePhoto::PilotBudget.where(id: 1).delete_all if @clean_budget
  end

  test "simultaneous claims with separate database connections award one whole plan" do
    travel_to Time.utc(2026, 12, 13, 12) do
      gate = Concurrent::CyclicBarrier.new(2)
      candidates = [ [ 1, 2, 3 ], [ 4, 5, 6 ] ]
      threads = candidates.map do |recipe_ids|
        Thread.new do
          RecipePhoto::PilotBudget.with_connection do |connection|
            raise "A second database connection did not reach the race" unless gate.wait(5)

            [ recipe_ids, connection.object_id, RecipePhoto::PilotBudget.claim!(recipe_ids) ]
          end
        end
      end
      results = threads.map(&:value)
      winners = results.select(&:last)
      assert_equal 2, results.map { |_, connection, _| connection }.uniq.size
      assert_equal 1, winners.size
      RecipePhoto::PilotBudget.uncached do
        assert_equal winners.sole.first, RecipePhoto::PilotBudget.find(1).recipe_ids
      end
    end
  end

  test "previously spent attempts survive a hold for the current UTC day" do
    travel_to Time.utc(2026, 12, 13, 12)
    RecipePhoto::PilotBudget.create!(id: 1, attempts: 3)

    assert_not RecipePhoto::PilotBudget.claim!([ 1, 2, 3 ])
    assert_equal Date.new(2026, 12, 13), RecipePhoto::PilotBudget.find(1).window_on
    assert_equal 3, RecipePhoto::PilotBudget.find(1).attempts

    travel_to Time.utc(2026, 12, 14)
    assert RecipePhoto::PilotBudget.claim!([ 4, 5, 6 ])
    assert_equal 0, RecipePhoto::PilotBudget.find(1).attempts
  end

  test "the migration retains a spent legacy counter and stamps its UTC day" do
    require Rails.root.join("db/migrate/20261213000000_add_daily_window_to_recipe_photo_pilot_budgets")

    RecipePhoto::PilotBudget.with_connection do |connection|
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
  ensure
    RecipePhoto::PilotBudget.reset_column_information
  end
end
