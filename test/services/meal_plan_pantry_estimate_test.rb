require "minitest/autorun"
require_relative "../../app/services/meal_plan_pantry_estimate"

class MealPlanPantryEstimateTest < Minitest::Test
  def test_consumes_stock_in_meal_order_without_changing_pantry
    pantry = [ [ " Eggs ", 0, "eggs" ], [ "egg", 2, "pieces" ] ]
    repeated_row = row("eggs", "1", "piece").merge("id" => 12)
    breakfast = meal("breakfast", repeated_row.dup, repeated_row.dup)
    lunch = meal("lunch", repeated_row.dup)
    dinner = meal("dinner", repeated_row.dup)
    meals = [ dinner, lunch, breakfast ]

    annotate(pantry, meals)

    assert_equal %w[dinner lunch breakfast], meals.map { |entry| entry.fetch("meal_type") }
    assert_equal [ { "status" => "covered" }, { "status" => "covered" } ], previews(breakfast)
    shortage = { "status" => "short", "missing_quantity" => "1", "missing_unit" => "piece",
      "earlier_meals" => [ "breakfast" ] }
    assert_equal [ shortage ], previews(lunch)
    assert_equal [ shortage ], previews(dinner)
    assert_equal [ [ " Eggs ", 0, "eggs" ], [ "egg", 2, "pieces" ] ], pantry
  end

  def test_incomparable_breakfast_amount_propagates_only_to_the_same_ingredient
    pantry = [ [ "rice", 200, "g" ], [ "eggs", 2, "pieces" ] ]
    breakfast = meal("breakfast", row("rice", "1", "cup"), row("eggs", "2", "egg"))
    lunch = meal("lunch", row("rice", "100", "g"), row("egg", "1", "count"))

    annotate(pantry, [ breakfast, lunch ])

    assert_equal [ { "status" => "check_amount" }, { "status" => "covered" } ], previews(breakfast)
    assert_equal({ "status" => "check_amount", "earlier_meals" => [ "breakfast" ] }, previews(lunch)[0])
    assert_equal "short", previews(lunch)[1]["status"]
    assert_equal "1", previews(lunch)[1]["missing_quantity"]
  end

  def test_known_coverage_wins_over_unknown_pantry_quantity_but_an_exact_shortage_does_not
    pantry = [ [ "rice", 150, "g" ], [ "rice", nil, "g" ] ]
    breakfast = meal("breakfast", row("rice", "0.1", "kilograms"))
    lunch = meal("lunch", row("rice", "0.06", "kg"))

    annotate(pantry, [ breakfast, lunch ])

    assert_equal [ { "status" => "covered" } ], previews(breakfast)
    assert_equal [ { "status" => "check_amount" } ], previews(lunch)
  end

  def test_missing_measurable_stock_is_short_and_invalid_recipe_amount_is_unknown
    breakfast = meal("breakfast", row("rice", "0.25", "cups"), row("egg", "NaN", "pieces"))

    annotate([], [ breakfast ])

    assert_equal [
      { "status" => "short", "missing_quantity" => "0.25", "missing_unit" => "cup" },
      { "status" => "check_amount" }
    ], previews(breakfast)
  end

  def test_sums_compatible_entries_and_uses_the_recipe_unit_for_the_shortage
    pantry = [ [ "rice", 200, "g" ], [ "rice", 0.1, "kg" ], [ "rice", 0, "cup" ] ]
    breakfast = meal("breakfast", row("rice", "0.25", "kg"))
    lunch = meal("lunch", row("rice", "0.075", "kg"))

    annotate(pantry, [ lunch, breakfast ])

    assert_equal [ { "status" => "covered" } ], previews(breakfast)
    assert_equal [ { "status" => "short", "missing_quantity" => "0.025", "missing_unit" => "kg",
      "earlier_meals" => [ "breakfast" ] } ], previews(lunch)
  end

  private

  def annotate(pantry, meals)
    MealPlanPantryEstimate.new(pantry_items: pantry).annotate!(meals)
  end

  def meal(type, *rows)
    { "meal_type" => type, "recipe" => { "recipe_ingredients" => rows } }
  end

  def row(name, quantity, unit)
    { "quantity" => quantity, "unit" => unit, "ingredient" => { "ingredient_name" => name } }
  end

  def previews(meal)
    meal.dig("recipe", "recipe_ingredients").map { |entry| entry.fetch("pantry_preview") }
  end
end
