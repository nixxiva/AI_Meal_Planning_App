require "test_helper"

class MealIngredientRulesTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  test "plan choices are measured and compatible even with several restrictions" do
    preferences = {
      dietary_preferences: [ "vegan", "gluten free" ], disliked_ingredients: [ "pechay" ], pantry_items: [], recipes: [], allergies: []
    }
    policy = MealFoodPolicy.new(preferences)
    prompt = MealPlanGeneratorService.new(nil).send(:plan_prompt, preferences, policy)
    choices = prompt.lines.find { |line| line.start_with?("Preferred foods: ") }
    names = JSON.parse(choices.delete_prefix("Preferred foods: "))
    assert_includes names, "dry mung beans"
    refute_includes names, "pechay"
    refute_match(/bangus|tilapia|chicken|\begg\b|oats/i, prompt)
    names.each do |name|
      assert_nil policy.issue_for(name)
      assert RecipeIngredientMeasurement.resolve(name, 100, "g", mass_grams_per_unit: 1)
    end
  end

  test "maintenance references use measured mass and omit conflicting foods" do
    preferences = { dietary_preferences: [ "vegan" ], disliked_ingredients: [ "pechay" ], pantry_items: [], recipes: [], allergies: [] }
    policy = MealFoodPolicy.new(preferences)
    prompt = MealPlanGeneratorService.new(nil, target_kcal: 2275).send(:plan_prompt, preferences, policy)
    line = prompt.lines.find { |entry| entry.start_with?("Preferred foods (kcal per 100 g): ") }
    assert line
    foods = JSON.parse(line.split(": ", 2).last)
    assert_equal 347, foods["dry mung beans"]
    refute_equal foods["dry mung beans"], foods.fetch("unsalted boiled mung beans")
    refute_match(/bangus|tilapia|chicken|pechay|\begg\b/i, line)
    portion_line = prompt.lines.find { |entry| entry.start_with?("Measured portions (kcal): ") }
    assert portion_line
    refute_match(/bangus|tilapia|chicken|pechay|\begg\b/i, portion_line)
    foods.each do |name, kcal|
      assert_nil policy.issue_for(name)
      measured = RecipeIngredientMeasurement.resolve(name, 100, "g", mass_grams_per_unit: 1)
      assert_in_delta measured.dig("totals", "total_calories"), kcal, 0.01
    end
  end

  test "peanut restriction keeps verified chicken and rice options" do
    guidance = MealIngredientRules.guidance(MealFoodPolicy.new(allergies: [ "peanuts" ]))
    assert_includes guidance, "raw boneless skinless chicken thigh"
    assert_includes guidance, "raw boneless skinless chicken breast"
    assert_includes guidance, "cooked white rice"
    assert_includes guidance, "grilled bangus"
  end

  test "P28 raw chicken breast uses the plain meat-only reference for measured mass" do
    name = "raw boneless skinless chicken breast"
    result = RecipeIngredientMeasurement.resolve(name, 100, "g", mass_grams_per_unit: 1)
    assert_equal "USDA SR Legacy FDC 171077", result.fetch("source")
    assert_equal [ 120, 22.5, 0, 2.62 ], result.fetch("totals").values_at("total_calories", "total_protein", "total_carbs", "total_fat")
    assert_nil RecipeIngredientMeasurement.resolve(name, 1, "piece", mass_grams_per_unit: nil)
    assert_nil MealFoodPolicy.new(allergies: [ "peanuts" ]).issue_for(name)
    %w[vegan vegetarian].each do |diet|
      assert_equal "restricted_food", MealFoodPolicy.new(dietary_preferences: [ diet ]).issue_for(name)
    end
    [ "chicken breast", "raw chicken breast with skin", "#{name} with added solution" ].each do |other|
      assert_nil RecipeIngredientMeasurement.resolve(other, 100, "g", mass_grams_per_unit: 1)
    end
  end

  test "the 18 recorded meals need specificity on exactly the observed ambiguous inputs" do
    meals = JSON.parse(file_fixture("filipino_ai_meals.json").read).flatten
    issues = meals.flat_map { |meal| meal.dig("recipe", "ingredients") }.filter_map do |row|
      name, unit = row.values_at("name", "unit")
      [ name, unit ] if MealIngredientRules.issue_for(name, unit)
    end
    assert_equal({
      [ "oil", "ml" ] => 3, [ "cooking oil", "tsp" ] => 4, [ "bangus", "g" ] => 4,
      [ "salt", "pinch" ] => 4, [ "rice", "cup" ] => 2, [ "rice", "g" ] => 1,
      [ "munggo", "g" ] => 2, [ "chicken breast", "g" ] => 2,
      [ "mixed vegetables", "g" ] => 1, [ "egg", "large" ] => 1
    }, issues.tally)
  end

  test "Filipino aliases and measurement issues return fixed guidance shared with the prompt" do
    {
      " Mantika " => "canola oil", "BANGUS" => "raw boneless bangus fillet", "kanin" => "cooked white rice",
      "monggo" => "dry mung beans", "dibdib ng manok" => "skinless", "itlog" => "large raw egg",
      "halo-halong gulay" => "separate"
    }.each do |name, example|
      issue = MealIngredientRules.issue_for(name, "g")
      assert_includes issue.fetch(:hint), example
      assert_includes MealIngredientRules.guidance, issue.fetch(:hint)
    end
    assert_equal "imprecise_unit", MealIngredientRules.issue_for("asin", " KURot ").fetch(:code)
    assert_equal "imprecise_unit", MealIngredientRules.issue_for("cinnamon", "pinches").fetch(:code)
  end

  test "specific foods do not need USDA coverage and partial word matches do not trigger a correction" do
    [ "calamansi juice", "raw boneless skinless chicken breast", "grilled bangus", "dry mung beans",
      "unsalted boiled mung beans", "cooked white rice", "eggplant", "rice vinegar", "coconut oil",
      "malaking hilaw na itlog", "inihaw na bangus", "nilagang munggo na walang asin" ].each do |name|
      assert_nil MealIngredientRules.issue_for(name, "g"), name
    end
  end
end
