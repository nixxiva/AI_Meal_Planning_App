require "test_helper"
require "minitest/mock"

class MealPreparationTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  setup do
    @user = User.new(allergy_status: "none", email: "preparation@example.test", password: "password123", first_name: "Meal", last_name: "Test", role: "member")
    @user.skip_confirmation!
    @user.save!
    @user.dietary_preferences.create!(pref_name: "Filipino cuisine")
    token = JWT.encode({ sub: @user.id.to_s, jti: @user.jti, scp: "user", exp: 1.hour.from_now.to_i },
      Rails.application.credentials.devise_jwt_secret_key!, "HS256")
    @headers = { "Authorization" => "Bearer #{token}" }
    @initial, @bangus, @munggo, @tilapia = JSON.parse(file_fixture("filipino_preparation.json").read)
    @fish_first, @fish_retry, @rice_first, @rice_retry, @tilapia_first = JSON.parse(file_fixture("filipino_p23.json").read)
    @bangus_day, @bangus_second, @chicken_day, @chicken_second, @okra_day, @okra_second = JSON.parse(file_fixture("filipino_p28.json").read)
  end

  test "a thermometer reminder before cooking never permits a partial save" do
    meals = JSON.parse(file_fixture("filipino_p34.json").read).fetch(2)
    meals.last.dig("recipe", "steps").unshift("Use a food thermometer to check chicken reaches 74°C internally after cooking.")
    assert_includes assert_rejected(meals, meals), "chicken_doneness"
  end

  test "P28 bangus prompt distinguishes a plated portion from a fillet to grill" do
    feedback = assert_rejected(@bangus_day, @bangus_second)
    hints = correction_hints(feedback)
    assert_includes hints.first, "grilled bangus"
    refute_includes hints.first, "raw boneless"
    assert_includes hints.last, "raw boneless bangus fillet"
    assert_includes hints.last, "cooked through"
  end

  test "P28 correction must fix both the breakfast fish and dinner's unlisted okra" do
    @user.disliked_ingredients.create!(ingredient_name: "pork")
    hints = correction_hints(assert_rejected(@okra_day, @okra_second))
    assert_includes hints.first, "cooked through"
    assert_includes hints.last, "okra"
  end

  test "P28 restricted chicken and rice correction gives one compatible action per food" do
    @user.allergies.create!(allergy_name: "peanuts")
    feedback = assert_rejected(@chicken_day, @chicken_second)
    errors = JSON.parse(feedback.lines.find { |line| line.start_with?("[{") })
    assert_equal %w[chicken_doneness rice_preparation unverified_food], errors.pluck("code").sort
    hints = errors.reject { |issue| issue["code"] == "chicken_doneness" }.pluck("hint").uniq
    assert_includes hints.sole, "cooked white rice"
    assert_includes hints.sole, "Remove"
  end

  test "P28 simulated plated bangus correction saves the cooked weight" do
    revised = @bangus_second.deep_dup
    revised.first.dig("recipe", "ingredients").last["name"] = "grilled bangus"
    assert_saved(@bangus_day, revised, [ 653.74, 293.06, 264.18 ])
  end

  test "P28 simulated rice correction preserves the original chicken cut" do
    @user.allergies.create!(allergy_name: "peanuts")
    revised = @chicken_second.deep_dup
    dinner = revised.last.fetch("recipe")
    dinner["ingredients"].reject! { |food| [ "raw white rice", "water" ].include?(food["name"]) }
    dinner["steps"].reject! { |step| step.start_with?("Boil") }
    dinner["steps"].insert(-2, "Use a food thermometer to verify the chicken reaches an internal temperature of at least 74°C before serving.")
    assert_saved(@chicken_day, revised, [ 347.0, 186.6, 393.06 ])
  end

  test "P28 simulated tilapia correction removes only the stray dinner instruction" do
    @user.disliked_ingredients.create!(ingredient_name: "pork")
    revised = @okra_second.deep_dup
    revised.last.dig("recipe", "steps")[0] = "Chop the ampalaya into small pieces."
    assert_saved(@okra_day, revised, [ 407.66, 258.86, 394.86 ])
  end

  test "the recorded correction replaces grilled bangus with raw fish but keeps the reheating step" do
    assert_rejected(@initial, @bangus)
  end

  test "the recorded munggo bowl lists raw rice and serves the same weight cooked" do
    @user.allergies.create!(allergy_name: "peanuts")
    assert_rejected(@munggo, @munggo)
  end

  test "the recorded tilapia fried rice stir fries raw rice without cooking it first" do
    @user.disliked_ingredients.create!(ingredient_name: "pork")
    assert_rejected(@tilapia, @tilapia)
  end

  # These three P18 cases simulate a successful second reply.
  test "a revised fish step gives complete saved meals with weighed black pepper" do
    revised = @bangus.deep_dup
    revised[0]["recipe"]["steps"][3] = "Add 50 g of raw boneless bangus fillet and stir-fry until cooked through."
    assert_saved(@bangus, revised, [ 354.06, 109.97, 312.06 ])
  end

  test "using cooked rice for the bowl and measuring olive oil in ml gives the expected calories" do
    @user.allergies.create!(allergy_name: "peanuts")
    revised = @munggo.deep_dup
    revised[0]["recipe"]["ingredients"].last["name"] = "cooked white rice"
    assert_saved(@munggo, revised, [ 342.28, 186.6, 292.78 ])
  end

  test "revising the fried rice ingredient and step together preserves the cooked weight" do
    @user.disliked_ingredients.create!(ingredient_name: "pork")
    revised = @tilapia.deep_dup
    breakfast = revised.first.fetch("recipe")
    breakfast["ingredients"][3]["name"] = "cooked white rice"
    breakfast["steps"][0] = "Chop the raw tilapia into small pieces."
    breakfast["steps"][2] = "Add the chopped tilapia and cook until cooked through."
    breakfast["steps"][3].sub!("raw unenriched long grain white rice", "cooked white rice")
    assert_saved(@tilapia, revised, [ 336.56, 217.5, 182.0 ])
  end

  test "P23 recorded bangus correction succeeds with the measured raw and grilled portions" do
    assert_saved(@fish_first, @fish_retry, [ 558.74, 240.56, 156.18 ])
  end

  test "P23 rice errors reject both attempts independently of peanut restrictions" do
    [ false, true ].each do |restricted|
      @user.allergies.create!(allergy_name: "peanuts") if restricted
      feedback = assert_rejected(@rice_first, @rice_retry)
      errors = JSON.parse(feedback.lines.find { |line| line.start_with?("[{") })
      rice = errors.find { |issue| issue["code"] == "rice_preparation" }
      assert_equal "breakfast.recipe.steps", rice.fetch("path")
      assert_includes rice.fetch("hint"), "cooked white rice"
      assert_equal restricted, errors.any? { |issue| issue["code"] == "unverified_food" }
    end
  end

  test "P23 simulated correction names the 150 g cooked portion already in the serving step" do
    @user.allergies.create!(allergy_name: "peanuts")
    revised = @rice_first.deep_dup
    revised.first.dig("recipe", "ingredients").last.merge!("name" => "cooked white rice", "quantity" => 150)
    assert_saved(@rice_first, revised, [ 540.5, 186.6, 269.28 ])
  end

  test "P23 boiled rice can be fried without guessing the variety or retrying for missing nutrition" do
    @user.disliked_ingredients.create!(ingredient_name: "pork")
    assert_saved(@tilapia_first, nil, [ nil, 321.12, 191.8 ])
    breakfast = @user.meal_plans.sole.meal_plan_recipes.find_by!(meal_type: :breakfast).recipe
    rice = breakfast.recipe_ingredients.find { |line| line.ingredient.ingredient_name == "raw white rice" }
    assert_nil rice.nutrition_measure
  end

  private

  def correction_hints(feedback)
    JSON.parse(feedback.lines.find { |line| line.start_with?("[{") }).pluck("hint")
  end

  def generate(*replies)
    calls = 0
    client = Object.new
    prompts = []
    client.define_singleton_method(:generate_meal_plan) do |prompt, **|
      prompts << prompt
      calls += 1
      replies.fetch(calls - 1).to_json
    end
    OpenaiService.stub(:new, client) do
      post "/api/v1/users/#{@user.id}/meal_plans/generate", headers: @headers, as: :json
    end
    assert_equal replies.size, calls
    assert_includes prompts.first, MealIngredientRules::RICE_HINT
    assert_includes prompts.first, MealIngredientRules::FISH_HINT
    assert_match(/(?:breakfast|lunch|dinner)\.recipe\./, prompts.last) if calls == 2
    prompts.last
  end

  def assert_rejected(first, second)
    feedback = nil
    assert_no_difference %w[MealPlan.count Recipe.count MealPlanRecipe.count Ingredient.count RecipeIngredient.count RecipePhoto.count] do
      feedback = generate(first, second)
    end
    assert_response :unprocessable_entity
    assert_equal "Could not validate all three meals. No plan was saved.", response.parsed_body.fetch("error")
    feedback
  end

  def assert_saved(first, second, calories)
    generate(*[ first, second ].compact)
    assert_response :success, response.body
    plan = @user.meal_plans.sole
    assert_equal 3, plan.meal_plan_recipes.count
    (second || first).zip(calories).each do |meal, kcal|
      recipe = plan.meal_plan_recipes.find_by!(meal_type: meal.fetch("meal_type")).recipe
      expected = meal.dig("recipe", "ingredients").map { |item| item.values_at("name", "quantity", "unit") }
      saved = recipe.recipe_ingredients.includes(:ingredient).map { |line| [ line.ingredient.ingredient_name, Float(line.quantity), line.unit ] }
      assert_equal expected.sort, saved.sort
      get "/api/v1/recipes/#{recipe.id}", headers: @headers
      assert_response :success
      details = response.parsed_body.dig("data", "recipe")
      assert_equal !kcal.nil?, details.fetch("nutrition_available")
      if kcal.nil?
        assert_nil details.fetch("total_calories")
      else
        assert_equal kcal, details.fetch("total_calories"), recipe.title
      end
    end
  end
end
