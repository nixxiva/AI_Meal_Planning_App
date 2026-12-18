require "test_helper"
require "minitest/mock"

class MaintenanceGenerationTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []
  PLAN_COUNTS = %w[MealPlan.count Recipe.count MealPlanRecipe.count Ingredient.count RecipeIngredient.count RecipePhoto.count].freeze

  setup do
    @user = User.new(allergy_status: "none", email: "maintenance@example.test", password: "password123", first_name: "Meal", last_name: "Test", role: "member",
      health_goal: HealthGoal.create!(goal_name: "Weight Loss"))
    @user.skip_confirmation!
    @user.save!
    token = JWT.encode({ sub: @user.id.to_s, jti: @user.jti, scp: "user", exp: 1.hour.from_now.to_i },
      Warden::JWTAuth.config.secret, "HS256")
    @headers = { "Authorization" => "Bearer #{token}" }
    @opt_in = { full_day_maintenance: true }
  end

  test "missing or outdated estimates and malformed consent fail before requesting meals" do
    assert_no_difference PLAN_COUNTS do
      generate
      assert_response :unprocessable_entity
      assert_equal "maintenance_unavailable", response.parsed_body["code"]
      save_profile
      [ "true", 1, nil, [] ].each do |flag|
        generate(params: { full_day_maintenance: flag })
        assert_response :unprocessable_entity
      end
      @user.energy_profile.update!(confirmed_at: 13.months.ago)
      generate
      assert_response :unprocessable_entity
      assert_equal "maintenance_unavailable", response.parsed_body["code"]
    end
  end

  test "only the confirmed owner can use the estimate" do
    save_profile
    generate(owner: @user.id + 1)
    assert_response :forbidden
    @user.update_column(:confirmed_at, nil)
    generate
    assert_response :unauthorized
  end

  test "regular requests remain untargeted even with an estimate" do
    save_profile
    [ {}, { full_day_maintenance: false } ].each do |params|
      prompts = generate(day(0.3), params: params)
      assert_response :success, response.body
      refute_includes prompts.first, "2124"
      assert_includes prompts.first, "Oat bowl"
      refute_includes prompts.first, "kcal per meal"
      assert_includes prompts.first, "Weight Loss"
    end
  end

  test "one correction shares only the maintenance estimate and saves the corrected portions" do
    save_profile
    prompts = generate(day(0.3), day)
    assert_response :success, response.body
    prompts.each do |prompt|
      assert_includes prompt, "2124"
      assert_includes prompt, "about 708 kcal per meal"
      assert_includes prompt, "chronological"
      refute_includes prompt, "array of objects with"
      line = prompt.lines.find { |entry| entry.start_with?("Preferred foods (kcal per 100 g): ") }
      assert line
      foods = JSON.parse(line.split(": ", 2).last)
      assert_equal 129, foods["cooked white rice"]
      assert_equal 148, foods["raw boneless bangus fillet"]
      assert_equal 190, foods["grilled bangus"]
      assert_includes prompt, "Never treat counts or ml as grams"
      assert_equal 120, foods["raw boneless skinless chicken breast"]
      assert_equal 0, foods["water"]
      examples = prompt.lines.find { |entry| entry.start_with?("Measured portions (kcal): ") }
      assert examples
      portions = JSON.parse(examples.delete_prefix("Measured portions (kcal): "))
      assert_equal 193.5, portions["150 g cooked white rice"]
      assert_equal 71.5, portions["1 large raw egg"]
      assert_equal 39.78, portions["5 ml canola oil"]
      assert_includes prompt, "1911.6–2336.4 kcal"
      refute_includes prompt, "Oat bowl"
      refute_match(/age_years|height_cm|weight_kg|female|low_active|Weight Loss|maintenance@example/i, prompt)
    end
    assert_includes prompts.last, "energy_low"
    refute_includes prompts.last, "Keep unaffected meals"
    assert_includes prompts.last, "breakfast 171 kcal"
    assert_includes prompts.last, "lunch 215 kcal"
    assert_includes prompts.last, "dinner 215 kcal"
    assert_includes prompts.last, "1523 kcal"
    refute_match(/estimated_daily_kcal|energy_profile|weight_kg|height_cm/, response.body)
    recipes = @user.meal_plans.sole.meal_plan_recipes.order(:meal_type).map(&:recipe)
    calories = recipes.map do |recipe|
      get "/api/v1/recipes/#{recipe.id}", headers: @headers
      assert_response :success
      response.parsed_body.dig("data", "recipe", "total_calories")
    end
    assert_equal [ 568.5, 717.0, 717.0 ], calories
    assert_equal 2002.5, calories.sum
  end

  test "a valid first day requires no correction" do
    save_profile
    prompts = generate(day, params: @opt_in.merge(target_kcal: 700, estimated_daily_kcal: 700))
    assert_response :success, response.body
    assert_includes prompts.first, "2124 kcal"
    assert_equal 3, @user.recipes.count
  end

  test "unreadable estimates cannot silently fall back to a regular day" do
    save_profile
    @user.energy_profile.update!(encrypted_measurements: "corrupted")
    generate
    assert_response :unprocessable_entity
    assert_equal "maintenance_unavailable", response.parsed_body["code"]
    assert_empty @user.meal_plans
  end

  test "a preparation error and low calories share one correction" do
    save_profile
    invalid = day(0.3)
    invalid.first["recipe"]["steps"] << "Add extra oil."
    assert_no_difference PLAN_COUNTS do
      prompts = generate(invalid, day(0.3))
      assert_includes prompts.last, "unmeasured_oil"
      assert_includes prompts.last, "energy_low"
      assert_response :unprocessable_entity
      assert_equal "maintenance_not_met", response.parsed_body["code"]
    end
  end

  test "over budget or incomplete nutrition exhausts the shared correction without writes" do
    save_profile
    unknown = day
    unknown.first["recipe"]["ingredients"].first["name"] = "raw white rice"
    unknown.first["recipe"]["steps"] = [ "Boil raw white rice in water until tender." ]
    assert_no_difference PLAN_COUNTS do
      { "energy_high" => day(2), "energy_unavailable" => unknown }.each do |code, candidate|
        prompts = generate(candidate, day(0.3))
        assert_response :unprocessable_entity
        assert_includes prompts.last, code
        assert_equal "maintenance_not_met", response.parsed_body["code"]
      end
    end
  end

  test "an in-range draft that double counts a batch never gets saved" do
    save_profile
    duplicate = mung_bean_day(dry_grams: 40)
    assert_nil MealPlanEnergy.new.issue_for(duplicate, target_kcal: 2124)
    assert_no_difference PLAN_COUNTS do
      prompts = generate(duplicate, duplicate)
      assert_includes prompts.last, '"code":"mung_bean_preparation"'
      assert_response :unprocessable_entity
      assert_equal "maintenance_not_met", response.parsed_body.fetch("code")
    end
  end

  test "one correction replaces the two lines with one measured mung bean portion" do
    save_profile
    duplicate = mung_bean_day(dry_grams: 200)
    corrected = mung_bean_day
    assert_equal "energy_high", MealPlanEnergy.new.issue_for(duplicate, target_kcal: 2124).fetch(:code)
    prompts = generate(duplicate, corrected)
    assert_includes prompts.last, '"code":"mung_bean_preparation"'
    refute_includes prompts.last, '"code":"energy_high"'
    assert_response :success, response.body

    recipes = @user.meal_plans.sole.meal_plan_recipes.includes(:recipe)
    dinner = recipes.find_by!(meal_type: :dinner).recipe
    foods = dinner.recipe_ingredients.includes(:ingredient).map { |line| line.ingredient.ingredient_name }
    assert_includes foods, "unsalted boiled mung beans"
    refute_includes foods, "dry mung beans"
    refute_includes dinner.instructions, "dry mung beans"
    totals = recipes.map { |entry| NutritionService.new.recipe_nutrition(entry.recipe).fetch(:total_calories) }
    assert_in_delta 2107.5, totals.sum, 0.001
  end

  private

  def mung_bean_day(dry_grams: nil)
    day.tap do |meals|
      dinner = meals.last.fetch("recipe")
      dinner["ingredients"] << { "name" => "unsalted boiled mung beans", "quantity" => 100, "unit" => "g" }
      if dry_grams
        dinner["ingredients"] << { "name" => "dry mung beans", "quantity" => dry_grams, "unit" => "g" }
        dinner["steps"] = [ "Boil #{dry_grams} g of dry mung beans until tender, then set aside as unsalted boiled mung beans.",
          "Serve the chicken and cooked white rice with 100 g of unsalted boiled mung beans." ]
      else
        dinner["steps"] = [ "Serve the chicken and cooked white rice with 100 g of unsalted boiled mung beans." ]
      end
    end
  end

  def save_profile
    @user.build_energy_profile.confirm!(age_years: 25, equation_sex: "female", height_cm: 160, weight_kg: 55, activity_level: "low_active")
  end

  def generate(*replies, params: @opt_in, owner: @user.id)
    prompts = []
    client = Object.new
    client.define_singleton_method(:generate_meal_plan) do |prompt, **|
      prompts << prompt
      replies.fetch(prompts.size - 1).to_json
    end
    OpenaiService.stub(:new, client) do
      post "/api/v1/users/#{owner}/meal_plans/generate", params: params, headers: @headers, as: :json
    end
    assert_equal replies.size, prompts.size, response.body
    prompts
  end

  def day(scale = 1)
    %w[breakfast lunch dinner].map do |slot|
      breakfast = slot == "breakfast"
      rows = breakfast ? [ [ "dry rolled oats", 150 ], [ "water", 500 ] ] : [ [ "cooked white rice", 300 ], [ "roasted skinless chicken breast", 200 ] ]
      foods = rows.map { |name, grams| { "name" => name, "quantity" => grams * scale, "unit" => "g" } }
      step = breakfast ? "Simmer oats in water until thick." : "Serve sliced chicken on cooked rice."
      { "meal_type" => slot, "recipe" => { "title" => "#{slot} bowl", "steps" => [ step ], "ingredients" => foods } }
    end
  end
end
