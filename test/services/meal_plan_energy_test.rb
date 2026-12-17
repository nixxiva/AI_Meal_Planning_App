require "test_helper"

class MealPlanEnergyTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  test "correction reports measured meals by slot and the gap without changing ingredients" do
    meals = day
    meals.last.dig("recipe", "ingredients").first["quantity"] = 200
    original = meals.deep_dup
    energy = MealPlanEnergy.new
    hint = energy.issue_for(meals.reverse, target_kcal: 400).fetch(:hint)
    assert_includes hint, "dinner 258 kcal"
    assert_includes hint, "breakfast 129 kcal"
    assert_match(/reduce.*116 kcal/i, hint)
    assert_equal original, meals
    meals.last.dig("recipe", "ingredients").first["name"] = "unknown"
    refute_includes energy.issue_for(meals, target_kcal: 400).fetch(:hint), "129 kcal"
  end

  test "P34 incomplete and short days require distinct corrections without database access" do
    ambiguous, *days = JSON.parse(file_fixture("filipino_p34.json").read)
    energy = MealPlanEnergy.new
    assert_no_queries_match(/SELECT|INSERT|UPDATE|DELETE/i) do
      issue = energy.issue_for(ambiguous, target_kcal: 2124)
      assert_equal "day", issue[:path]
      assert_equal "energy_unavailable", issue[:code]
      assert_includes issue[:hint], "grams"
      days.each do |meals|
        issue = energy.issue_for(meals, target_kcal: 2124)
        assert_equal "energy_low", issue[:code]
        assert_includes issue[:hint], "2124"
      end
      assert_nil energy.issue_for(days.first, target_kcal: 1600)
      assert_equal "energy_low", energy.issue_for(day("water", 100), target_kcal: 2124)[:code]
    end
  end

  test "accepts both ten percent boundaries and checks outside them before display rounding" do
    energy = MealPlanEnergy.new
    # Three portions at 129 kcal per 100 g give 1741.5 and 2128.5 kcal.
    check = ->(grams) { energy.issue_for(day("cooked white rice", grams), target_kcal: 1935) }
    assert_nil check.call(450)
    assert_nil check.call(550)
    assert_equal "energy_low", check.call(449.999)[:code]
    assert_equal "energy_high", check.call(550.001)[:code]
  end

  test "P34 candidate totals use the listed amounts without writing or reading database records" do
    ambiguous, *days = JSON.parse(file_fixture("filipino_p34.json").read)
    assert_no_queries_match(/SELECT|INSERT|UPDATE|DELETE/i) do
      assert_unavailable(ambiguous)
      days.zip([ 1516.72, 662.56, 611.32 ]).each do |meals, expected|
        original = meals.deep_dup
        result = MealPlanEnergy.new.assess(meals)
        assert result.fetch(:nutrition_available)
        assert_in_delta expected, result.fetch(:total_calories), 0.000001
        assert_equal original, meals
      end
    end
  end

  test "adds before rounding and counts repeated foods across meals" do
    result = MealPlanEnergy.new.assess(day("cooked white rice", 0.1))
    assert_in_delta 0.387, result.fetch(:total_calories), 0.000001
    zero = MealPlanEnergy.new.assess(day("water", 100))
    assert zero.fetch(:nutrition_available)
    assert_equal 0, zero.fetch(:total_calories)
  end

  test "incomplete or duplicate slots cannot pass as a full day" do
    meals = day
    [ nil, {}, [], meals.take(2), meals + [ meals.first ], [ meals.first, meals.first, meals.last ] ].each do |input|
      assert_unavailable(input)
    end
    [ nil, "invalid", {}, { "ingredients" => [] }, { "ingredients" => [ nil ] } ].each do |recipe|
      assert_unavailable(meals.deep_dup.tap { |copy| copy.first["recipe"] = recipe })
    end
    meals.first["recipe_unavailable"] = true
    assert_unavailable(meals)
  end

  test "does not double count a line that persistence would collapse" do
    meals = day
    lines = meals.first.dig("recipe", "ingredients")
    lines << lines.first.merge("name" => " COOKED WHITE RICE ")
    assert_unavailable(meals)
  end

  test "rejects incomplete measurements and invalid or overflowing totals" do
    [ nil, "20", 0, -1, Float::INFINITY, Float::NAN, 10**310 ].each do |quantity|
      assert_unavailable(day("water", quantity))
    end
    assert_unavailable(day("cooked white rice", 1e308))
    [ { "name" => "mystery" }, { "name" => [] }, { "unit" => "pinch" }, { "unit" => nil } ].each do |change|
      meals = day
      meals.last.dig("recipe", "ingredients").first.merge!(change)
      assert_unavailable(meals)
    end
  end

  private

  def day(name = "cooked white rice", quantity = 100)
    %w[breakfast lunch dinner].map do |slot|
      food = { "name" => name, "quantity" => quantity, "unit" => "g" }
      { "meal_type" => slot, "recipe" => { "ingredients" => [ food ] } }
    end
  end

  def assert_unavailable(meals)
    result = MealPlanEnergy.new.assess(meals)
    assert_equal false, result.fetch(:nutrition_available)
    assert_nil result.fetch(:total_calories)
  end
end
