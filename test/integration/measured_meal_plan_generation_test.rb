require "test_helper"
require "minitest/mock"

class MeasuredMealPlanGenerationTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  PLAN_COUNTS = %w[MealPlan.count Recipe.count MealPlanRecipe.count Ingredient.count RecipeIngredient.count RecipePhoto.count].freeze
  CASES = [
    [ [ 25, "female", 160, 55, "low_active" ], 2124, nil, nil,
      [ [ "cooked white rice", 400, "g" ], [ "bangus", 150, "g" ], [ "pechay", 150, "g" ], [ "bawang", 20, "g" ],
        [ "canola oil", 30, "ml" ], [ "large raw egg", 2, "eggs" ] ] ],
    [ [ 40, "male", 175, 75, "inactive" ], 2515, "peanuts", nil,
      [ [ "munggo", 100, "g" ], [ "rice", 1, "cup" ], [ "tomato", nil, nil ], [ "chicken", 0, "g" ], [ "cooking oil", 2, "tsp" ] ] ],
    [ [ 22, "female", 165, 63, "low_active" ], 2275, nil, "pork",
      [ [ "raw tilapia", 160, "g" ], [ "ampalaya", 150, "g" ], [ "sariwang gata", 100, "ml" ], [ "okra", 100, "g" ], [ "sweet potato", 200, "g" ] ] ]
  ].freeze

  setup do
    @old_switch = ENV["MEAL_PLAN_MEASURED_PORTIONS"]
    ENV["MEAL_PLAN_MEASURED_PORTIONS"] = "1"
    @prompts = []
  end

  teardown do
    ENV["MEAL_PLAN_MEASURED_PORTIONS"] = @old_switch
  end

  test "Rails selects and saves measured portions for all three Filipino scenarios" do
    CASES.each_with_index do |(profile, target, allergy, dislike, pantry), index|
      user = member(index, profile)
      user.dietary_preferences.create!(pref_name: "none") if index == 1
      user.allergies.create!(allergy_name: allergy) if allergy
      user.disliked_ingredients.create!(ingredient_name: dislike) if dislike
      pantry.each do |name, amount, unit|
        user.pantry_items.create!(name: name, quantity: amount, unit: unit, ingredient: Ingredient.find_or_create_by!(ingredient_name: name))
      end
      before = user.pantry_items.order(:id).map(&:attributes)
      with_provider do |draft|
        recipe = draft.first.fetch("recipe")
        recipe["ingredients"].reverse!
        recipe["steps"].unshift(recipe["steps"].shift(2).join(" "))
        draft
      end
      assert_difference "MealPlan.count", 1 do
        generate(user)
        assert_response :ok, response.body
      end
      assert_equal index + 1, @prompts.size
      review = reviewed_day(@prompts.last)
      refute_match(/weight_kg|height_cm|age_years|equation_sex|activity_level|example\.test/i, @prompts.last)
      plan = user.meal_plans.sole
      totals = review.map do |meal|
        recipe = plan.meal_plan_recipes.find_by!(meal_type: meal.fetch("meal_type")).recipe
        expected = meal.dig("recipe", "ingredients").map { |item| item.values_at("name", "quantity", "unit") }
        saved = recipe.recipe_ingredients.includes(:ingredient).map { |line| [ line.ingredient.ingredient_name, line.quantity.to_f, line.unit ] }
        assert_equal expected.sort, saved.sort
        NutritionService.new.recipe_nutrition(recipe).fetch(:total_calories)
      end
      assert MealPlanEnergy.accepted_range(target).cover?(totals.sum.to_d), totals.inspect
      assert_equal before, user.pantry_items.order(:id).map(&:attributes)
      steps = review.first.dig("recipe", "steps")
      instructions = plan.meal_plan_recipes.find_by!(meal_type: :breakfast).recipe.instructions
      assert_equal steps.size - 1, instructions.lines.size
      assert_equal "1. #{steps.take(2).join(" ")}", instructions.lines.first.chomp
      assert_in_delta [ 2217.98, 2475.98, 2245.88 ][index], totals.sum, 0.001
      assert_plan_reopens(user, plan, review, totals)
    end
  end

  test "an empty pantry with a different estimate still saves a measured day" do
    user = member(0, [ 30, "female", 160, 55, "low_active" ])
    target = user.energy_profile.summary.fetch(:estimated_daily_kcal)
    assert_equal 2089, target
    with_provider { |draft| draft }

    assert_difference "MealPlan.count", 1 do
      generate(user)
      assert_response :ok, response.body
    end
    assert_equal 1, @prompts.size
    plan = user.meal_plans.sole
    expected = reviewed_day(@prompts.sole)
    totals = expected.map do |meal|
      recipe = plan.meal_plan_recipes.find_by!(meal_type: meal.fetch("meal_type")).recipe
      NutritionService.new.recipe_nutrition(recipe).fetch(:total_calories)
    end
    assert MealPlanEnergy.accepted_range(target).cover?(totals.sum.to_d), totals.inspect
    assert_empty user.pantry_items.reload
    assert_plan_reopens(user, plan, expected, totals)
  end

  test "a provider change to measured amounts, units, or cooking directions cannot be saved" do
    user = member(0, CASES.first.first)
    mutations = [
      ->(draft) { draft.first.dig("recipe", "ingredients").first["quantity"] += 1 },
      ->(draft) { draft.first.dig("recipe", "ingredients").first["unit"] = "kg" },
      ->(draft) { draft.first.dig("recipe", "ingredients").first["name"] = "dry mung beans" },
      ->(draft) { draft.first.dig("recipe", "steps") << "Finish with a spoonful of sugar." },
      ->(draft) { draft.last.dig("recipe", "steps").reject! { |step| step.include?("thermometer") } },
      ->(draft) { draft.first.dig("recipe", "steps").reverse! }
    ]
    mutations.each do |mutate|
      @prompts.clear
      with_provider do |draft|
        mutate.call(draft)
        draft
      end
      assert_no_difference PLAN_COUNTS do
        generate(user)
        assert_response :unprocessable_entity
        assert_equal "maintenance_not_met", response.parsed_body.fetch("code")
      end
      assert_equal 2, @prompts.size
      assert_equal reviewed_day(@prompts.first), reviewed_day(@prompts.last)
    end
  end

  test "a reviewable correction saves the original measured menu after one retry" do
    user = member(0, CASES.first.first)
    with_provider do |draft|
      if @prompts.size == 1
        draft.first.dig("recipe", "steps")[0] = "Serve without cooking."
      end
      draft
    end
    generate(user)
    assert_response :ok, response.body
    assert_equal 2, @prompts.size
    assert_equal reviewed_day(@prompts.first), reviewed_day(@prompts.last)
    refute_includes user.meal_plans.sole.meal_plan_recipes.find_by!(meal_type: :breakfast).recipe.instructions, "without cooking"
  end

  test "no compatible measured menu stops before calling the provider or saving" do
    user = member(0, CASES.first.first)
    user.dietary_preferences.create!(pref_name: "vegan")
    @provider = ->(*) { flunk "No provider expected when the measured menu is infeasible" }
    assert_no_difference PLAN_COUNTS do
      generate(user)
      assert_response :unprocessable_entity
      assert_equal "maintenance_not_met", response.parsed_body.fetch("code")
      assert_match(/no measured meal combination/i, response.parsed_body.fetch("error"))
    end
  end

  test "regular Generate still uses the original path with the pilot enabled" do
    user = member(0, CASES.first.first)
    provider = Object.new
    scenario = %w[breakfast lunch dinner].map do |slot|
      { "meal_type" => slot, "recipe" => { "title" => slot, "steps" => [ "Serve the cooked rice." ],
        "ingredients" => [ { "name" => "cooked white rice", "quantity" => 150, "unit" => "g" } ] } }
    end
    prompts = @prompts
    provider.define_singleton_method(:generate_meal_plan) do |prompt, **|
      prompts << prompt
      scenario.to_json
    end
    @provider = provider

    generate(user, maintenance: false)
    assert_response :ok, response.body
    assert_includes @prompts.sole, "Create a 1-day meal plan"
    refute_includes @prompts.sole, "Reviewed meal plan"
  end

  private

  def assert_plan_reopens(user, plan, reviewed, totals)
    path = "/api/v1/users/#{user.id}/meal_plans"
    headers = auth_headers(user)
    no_provider = ->(*) { flunk "Saved Plans reads must not call the provider" }
    OpenaiService.stub(:new, no_provider) do
      assert_no_difference PLAN_COUNTS + %w[MealPlanGeneration.count PantryItem.count] do
        get path, headers: headers
        assert_response :ok, response.body
        listed = response.parsed_body.sole
        assert_equal plan.id, listed.fetch("id")
        assert_ingredients_match(reviewed, listed)

        get "#{path}/#{plan.id}", headers: headers
        assert_response :ok, response.body
        reopened = response.parsed_body.fetch("data")
        assert_equal plan.id, reopened.fetch("id")
        assert_ingredients_match(reviewed, reopened)

        by_slot = reopened.fetch("meal_plan_recipes").index_by { |meal| meal.fetch("meal_type") }
        reviewed.zip(totals).each do |meal, kcal|
          recipe = by_slot.fetch(meal.fetch("meal_type")).fetch("recipe")
          get "/api/v1/recipes/#{recipe.fetch('id')}", headers: headers
          assert_response :ok, response.body
          details = response.parsed_body.dig("data", "recipe")
          assert_equal recipe.fetch("instructions"), details.fetch("instructions")
          assert_equal true, details.fetch("nutrition_available")
          assert_in_delta kcal, details.fetch("total_calories"), 0.011
        end
      end
    end
  end

  def assert_ingredients_match(reviewed, plan_json)
    by_slot = plan_json.fetch("meal_plan_recipes").index_by { |meal| meal.fetch("meal_type") }
    assert_equal %w[breakfast dinner lunch], by_slot.keys.sort
    reviewed.each do |meal|
      expected = meal.dig("recipe", "ingredients").map { |item| item.values_at("name", "quantity", "unit") }
      recipe = by_slot.fetch(meal.fetch("meal_type")).fetch("recipe")
      actual = recipe.fetch("recipe_ingredients").map { |line| [ line.dig("ingredient", "ingredient_name"), line.fetch("quantity").to_f, line.fetch("unit") ] }
      assert_equal expected.sort, actual.sort
    end
  end

  def member(index, profile)
    age, sex, height, weight, activity = profile
    user = User.new(allergy_status: "none", email: "p60-#{index}@example.test", password: "password123", first_name: "Meal", last_name: "Test", role: "member")
    user.skip_confirmation!
    user.save!
    user.dietary_preferences.create!(pref_name: "Filipino cuisine")
    user.build_energy_profile.confirm!(age_years: age, equation_sex: sex, height_cm: height, weight_kg: weight, activity_level: activity)
    user
  end

  def reviewed_day(prompt)
    line = prompt.lines.find { |part| part.start_with?("Reviewed meal plan: ") }
    assert line, "Personalized request did not contain the Rails-selected menu"
    JSON.parse(line.delete_prefix("Reviewed meal plan: "))
  end

  def with_provider(&transform)
    mock = Object.new
    response = lambda do |prompt|
      @prompts << prompt
      transform.call(reviewed_day(prompt)).to_json
    end
    mock.define_singleton_method(:generate_meal_plan) { |prompt, **| response.call(prompt) }
    @provider = mock
  end

  def generate(user, maintenance: true)
    OpenaiService.stub(:new, @provider) do
      RecipePhoto.stub(:enabled?, false) do
        post "/api/v1/users/#{user.id}/meal_plans/generate", as: :json, params: { full_day_maintenance: maintenance },
          headers: auth_headers(user)
      end
    end
  end

  def auth_headers(user)
    token = JWT.encode({ sub: user.id.to_s, jti: user.jti, scp: "user", exp: 1.hour.from_now.to_i },
      Warden::JWTAuth.config.secret, "HS256")
    { "Authorization" => "Bearer #{token}" }
  end
end
