require "test_helper"
require "minitest/mock"

class VerifiedRecipeMeasurementsTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []
  RICE = "regular unenriched long-grain white rice cooked without salt"
  EGG = "large whole raw egg"
  TUNA = "starkist 5 oz chunk light tuna in water drained"

  setup do
    @user = User.new(allergy_status: "none", email: "verified-measurements@example.test", password: "password123",
      first_name: "Verified", last_name: "Measurements", role: "member")
    @user.skip_confirmation!
    @user.save!
    token = JWT.encode({ sub: @user.id.to_s, jti: @user.jti, scp: "user", exp: 1.hour.from_now.to_i },
      Rails.application.credentials.devise_jwt_secret_key!, "HS256")
    @headers = { "Authorization" => "Bearer #{token}" }
  end

  {
    "half cup of cooked rice" => [ RICE, 0.5, "cup", 79, [ 102.7, 2.13, 22.25, 0.22 ] ],
    "five milliliters of olive oil" => [ "olive oil", 5, "ml", 4.5, [ 39.78, 0, 0, 4.5 ] ],
    "two large raw eggs" => [ EGG, 2, "eggs", 100, [ 143.0, 12.56, 0.72, 9.51 ] ],
    "half a drained labeled can" => [ TUNA, 0.5, "can", 56.5, [ 45.0, 10, 0, 0.25 ] ]
  }.each do |label, (name, quantity, unit, grams, expected_macros)|
    test "#{label} matches explicit grams in recipe and diary totals" do
      ingredient = seed_incorrect_profile(name)
      before = ingredient.attributes
      measured = create_recipe(name, quantity, unit)
      weighed = create_recipe(name, grams, "g")

      assert_equal expected_macros, measured.values_at(*macro_keys)
      assert_equal weighed.values_at(*macro_keys), measured.values_at(*macro_keys)
      assert_equal before, ingredient.reload.attributes
      assert_equal [ quantity.to_s, unit ], measured.fetch("ingredients").sole.values_at("quantity", "unit")
      saved_line = @user.recipes.find(measured.fetch("id")).recipe_ingredients.sole
      assert_equal grams, saved_line.nutrition_measure.fetch("grams")

      post diary_path, params: { meal_log: { recipe_id: measured.fetch("id"), quantity: 2 } },
        headers: @headers, as: :json
      assert_response :created
      get "#{diary_path}/today_totals", headers: @headers
      assert_response :success
      assert_equal true, response.parsed_body.fetch("nutrition_available")
      assert_equal (expected_macros.first * 2).round(2), response.parsed_body.fetch("calories")
    end
  end

  test "older and ambiguous ingredients remain unavailable with warm cached values" do
    ingredient = seed_incorrect_profile(RICE)
    legacy = @user.recipes.create!(title: "Older recipe", instructions: "Cook")
    legacy.recipe_ingredients.create!(ingredient: ingredient, quantity: 1, unit: "cup")
    post diary_path, params: { meal_log: { recipe_id: legacy.id, quantity: 1 } }, headers: @headers, as: :json
    assert_response :created

    create_recipe(RICE, 0.5, "cup")
    get "#{diary_path}/today_totals", headers: @headers
    assert_response :success
    assert_equal false, response.parsed_body.fetch("nutrition_available")
    patch "/api/v1/recipes/#{legacy.id}", params: recipe_payload(RICE, 1.0, "cup"), headers: @headers, as: :json
    assert_response :success
    assert_equal false, response.parsed_body.dig("data", "nutrition_available")
    patch "/api/v1/recipes/#{legacy.id}", params: recipe_payload(RICE, 0.5, "cup"), headers: @headers, as: :json
    assert_response :success
    assert_equal 102.7, response.parsed_body.dig("data", "total_calories")

    [ [ "raw long-grain white rice", "cup" ], [ "whole raw egg", "egg" ],
      [ "starkist 5 oz chunk light tuna in water", "can" ], [ RICE, "fluid ounces" ] ].each do |name, unit|
      seed_incorrect_profile(name) unless name == RICE
      data = create_recipe(name, 1, unit)
      assert_equal false, data.fetch("nutrition_available")
      assert_nil data.fetch("total_calories")
    end
  end

  test "AI plans and adjustments use the same reference without exposing the snapshot" do
    ingredient_row = { name: EGG, quantity: 2, unit: "eggs" }
    meals = %w[breakfast lunch dinner].map do |type|
      { meal_type: type, recipe: { title: type, steps: [ "Cook" ],
        ingredients: [ ingredient_row, ingredient_row, ingredient_row.merge(quantity: 1) ] } }
    end
    generated = nil
    with_reply(meals, substitute: true) do
      post "#{plans_path}/generate", headers: @headers, as: :json
      assert_response :success
      generated = response.parsed_body
    end
    plan = @user.meal_plans.find(generated.fetch("id"))
    recipe = plan.meal_plan_recipes.find_by!(meal_type: :breakfast).recipe
    assert_equal %w[1 2], recipe.recipe_ingredients.pluck(:quantity).sort
    assert_equal 214.5, recipe_details(recipe).fetch("total_calories")
    assert_no_snapshot(generated.fetch("meal_plan_recipes"))

    get plans_path, headers: @headers
    assert_response :success
    assert_no_snapshot(response.parsed_body.sole.fetch("meal_plan_recipes"))

    get "#{plans_path}/#{plan.id}", headers: @headers
    assert_response :success
    assert_no_snapshot(response.parsed_body.fetch("data").fetch("meal_plan_recipes"))

    with_reply({ title: "Adjusted", instructions: "Cook", ingredients: [ ingredient_row ] }) do
      post "/api/v1/recipes/#{recipe.id}/adjust", params: { target_calories: 143 }, headers: @headers, as: :json
      assert_response :success
      assert_equal 143.0, response.parsed_body.dig("data", "total_calories")
      assert_equal "met", response.parsed_body.dig("data", "target_status")
    end
  end

  test "a day of exact USDA matches retains the measured totals after reopening and logging" do
    meals = {
      "breakfast" => [ [ EGG, 2, "eggs" ], [ "raw white mushrooms", 100, "g" ], [ "olive oil", 1, "tsp" ] ],
      "lunch" => [ [ "cooked quinoa", 1, "cup" ], [ "roasted chicken breast meat only", 0.12, "kg" ] ],
      "dinner" => [ [ RICE, 0.5, "cup" ], [ "sweet potato baked in skin flesh only without salt", 180, "g" ],
        [ "roasted chicken breast meat only", 80, "g" ] ]
    }
    reply = meals.map do |type, items|
      ingredients = items.map { |name, quantity, unit| { name: name, quantity: quantity, unit: unit } }
      { meal_type: type, recipe: { title: type, steps: [ "Cook" ], ingredients: ingredients } }
    end
    with_reply(reply, substitute: true) do
      post "#{plans_path}/generate", headers: @headers, as: :json
      assert_response :success, response.body
    end

    plan = @user.meal_plans.sole
    get "#{plans_path}/#{plan.id}", headers: @headers
    assert_response :success
    assert_no_snapshot(response.parsed_body.fetch("data").fetch("meal_plan_recipes"))
    quinoa = plan.meal_plan_recipes.find_by!(meal_type: :lunch).recipe.recipe_ingredients
      .find_by!(ingredient: Ingredient.find_by!(ingredient_name: "cooked quinoa"))
    assert_equal [ 185, "USDA SR Legacy FDC 168917" ], quinoa.nutrition_measure.values_at("grams", "source")
    assert_nil quinoa.ingredient.calories_per_gram

    expected = {
      "breakfast" => [ 204.78, 15.65, 3.98, 14.35 ],
      "lunch" => [ 420, 45.36, 39.41, 7.84 ],
      "dinner" => [ 396.7, 30.56, 59.53, 3.35 ]
    }
    expected.each do |meal_type, macros|
      recipe = plan.meal_plan_recipes.find_by!(meal_type: meal_type).recipe
      details = recipe_details(recipe)
      assert_equal true, details.fetch("nutrition_available"), meal_type
      assert_equal macros, details.values_at(*macro_keys), meal_type
      post diary_path, params: { meal_log: { recipe_id: recipe.id, quantity: 1 } }, headers: @headers, as: :json
      assert_response :created
    end
    get "#{diary_path}/today_totals", headers: @headers
    assert_response :success
    assert_equal true, response.parsed_body.fetch("nutrition_available")
    assert_equal [ 1021.48, 91.57, 102.92, 25.53 ], response.parsed_body.values_at("calories", "protein", "carbs", "fat")
  end

  test "offline rice portions distinguish raw and cooked and decline ambiguous measures" do
    raw = "regular unenriched long-grain white rice raw"
    Rails.application.credentials.stub(:nutritionix, nil) do
      portions = [
        [ raw, 185, [ 675.25, 13.19, 147.91, 1.22 ] ],
          [ "raw long-grain unenriched white rice", 185, [ 675.25, 13.19, 147.91, 1.22 ] ],
          [ "uncooked long-grain unenriched white rice", 185, [ 675.25, 13.19, 147.91, 1.22 ] ],
        [ RICE, 158, [ 205.4, 4.25, 44.51, 0.44 ] ]
      ]
      portions.each do |name, grams, macros|
        by_volume = create_recipe(name, 1, "cup")
        assert_equal macros, by_volume.values_at(*macro_keys)
        assert_equal macros, create_recipe(name, grams, "g").values_at(*macro_keys)
      end
        [ [ "rice", "g" ], [ "raw white rice", "g" ], [ "uncooked white rice", "g" ],
          [ "raw white mushrooms", "cup" ], [ "quinoa", "bowl" ] ].each do |name, unit|
        details = create_recipe(name, 1, unit)
        assert_equal false, details.fetch("nutrition_available")
        assert_nil details.fetch("total_calories")
      end
    end
  end

  test "new USDA lines preserve older recipe and diary values using the same ingredient" do
    ingredient = seed_incorrect_profile("cooked quinoa")
    original = ingredient.attributes
    legacy = @user.recipes.create!(title: "Older quinoa", instructions: "Serve")
    legacy.recipe_ingredients.create!(ingredient: ingredient, quantity: 100, unit: "g")
    post diary_path, params: { meal_log: { recipe_id: legacy.id, quantity: 0.5 } }, headers: @headers, as: :json
    assert_response :created

    fresh = create_recipe("Cooked Quinoa", 100, "g")
    assert_equal [ 120, 4.4, 21.3, 1.92 ], fresh.values_at(*macro_keys)
    with_reply({ title: "Quinoa bowl", instructions: "Serve", ingredients: [
      { name: "cooked quinoa", quantity: 1, unit: "cup" }
    ] }) do
      post "/api/v1/recipes/#{fresh.fetch("id")}/adjust", params: { target_calories: 222 }, headers: @headers, as: :json
      assert_response :success
      assert_equal 222, response.parsed_body.dig("data", "total_calories")
      assert_equal "met", response.parsed_body.dig("data", "target_status")
    end
    assert_equal original, ingredient.reload.attributes
    assert_equal 900, recipe_details(legacy).fetch("total_calories")
    get "#{diary_path}/today_totals", headers: @headers
    assert_response :success
    assert_equal 450, response.parsed_body.fetch("calories")
  end

  test "Filipino ingredients produce offline totals without renaming shared pantry items" do
    garlic = seed_incorrect_profile("bawang")
    @user.pantry_items.create!(ingredient: garlic, name: "Bawang", quantity: 3, unit: "cloves")
    original = garlic.reload.attributes
    ingredients = [
      { ingredient_name: "Kangkong", quantity: 100, unit: "g" },
      { ingredient_name: "BAWANG", quantity: 2, unit: "cloves" },
      { ingredient_name: "Patis", quantity: 1, unit: "kutsara" }
    ]
    HTTParty.stub(:post, ->(*) { flunk "Unexpected external lookup" }) do
      post "/api/v1/recipes", params: { recipe: { title: "Kangkong at bawang", instructions: "Cook",
        recipe_ingredients: ingredients } }, headers: @headers, as: :json
      assert_response :success, response.body
    end
    recipe = @user.recipes.sole
    assert_equal [ 34.24, 3.89, 5.77, 0.23 ], recipe_details(recipe).values_at(*macro_keys)
    assert_equal [ 6, 18, 100 ], recipe.recipe_ingredients.map { |line| line.nutrition_measure.fetch("grams") }.sort
    assert_equal original, garlic.reload.attributes
    assert_equal "Bawang", @user.pantry_items.sole.name
    assert_equal garlic.id, recipe.recipe_ingredients.find_by!(ingredient: garlic).ingredient_id
  end

  test "Filipino names preserve distinct preparation, species and measured portions" do
    cases = [
      [ "Bangus (raw)", "milkfish, raw", 100, "gramo", 148 ],
      [ "Talong", "eggplant", 0.1, "kilo", 25 ],
      [ "Bawang", "garlic", 2, "butil", 8.94 ],
      [ "  Inihaw   na BANGUS ", "grilled milkfish", 100, "g", 190 ],
      [ "hilaw na bangus", "raw milkfish", 100, "g", 148 ],
      [ "tuyong monggo", "dry mung beans", 1, "tasa", 718.29 ],
      [ "nilagang munggo na walang asin", "boiled mung beans without salt", 1, "cup", 212.1 ],
      [ "togue", "mung bean sprouts", 1, "cup", 31.2 ],
      [ "pechay", "bok-choy", 100, "g", 13 ],
      [ "pechay Baguio", "napa cabbage", 100, "g", 16 ],
      [ "langis ng niyog", "coconut oil", 1, "kutsarita", 40.14 ],
      [ "asin", "table salt", 1, "tsp", 0 ]
    ]
    cases.each do |filipino, english, amount, unit, calories|
      local = create_recipe(filipino, amount, unit)
      assert_equal calories, local.fetch("total_calories"), filipino
      assert_equal create_recipe(english, amount, unit).values_at(*macro_keys), local.values_at(*macro_keys), filipino
    end
  end

  test "Filipino recipe inputs use food-specific portions and edible weights" do
    [
      [ "minced garlic", 6, "g", 8.94 ], [ "diced tomato", 60, "g", 10.8 ],
      [ "raw boneless bangus fillet", 130, "g", 192.4 ], [ "raw pork belly", 40, "g", 207.2 ],
      [ "patis", 1, "kutsarita", 2.1 ], [ "fish sauce", 5, "ml", 2.1 ],
      [ "tubig", 1.5, "tasa", 0 ], [ "water", 350, "ml", 0 ],
      [ "ground cinnamon", 0.5, "g", 1.24 ], [ "dry rolled oats", 45, "g", 170.55 ],
      [ "peeled ripe banana", 90, "g", 80.1 ], [ "cooked white rice", 150, "g", 193.5 ],
      [ "plain cooked white rice", 1, "cup", 203.82 ], [ "low-fat milk", 150, "milliliters", 65.58 ],
      [ "toyo", 1, "kutsara", 8.48 ], [ "suka", 1, "kutsara", 3.15 ],
      [ "pamintang buo", 1, "tsp", 7.28 ], [ "ground black pepper", 1, "tsp", 5.77 ]
    ].each do |name, quantity, unit, calories|
      details = create_recipe(name, quantity, unit)
      assert_equal calories, details.fetch("total_calories"), name
    end
  end

  test "survey nutrient numbers keep protein and carbs in their correct fields" do
    assert_equal [ 53, 8.14, 4.93, 0.57 ], create_recipe("toyo", 100, "g").values_at(*macro_keys)
    assert_equal [ 129, 2.67, 27.99, 0.28 ], create_recipe("cooked white rice", 100, "g").values_at(*macro_keys)
  end

  test "red onion and fresh coconut milk use their own USDA values" do
    assert_equal [ 44, 0.94, 9.93, 0.1 ], create_recipe("pulang sibuyas", 100, "g").values_at(*macro_keys)
    assert_equal [ 184, 1.83, 4.43, 19.07 ], create_recipe("sariwang gata", 80, "ml").values_at(*macro_keys)
    assert_equal create_recipe("fresh coconut milk", 1, "cup").values_at(*macro_keys),
      create_recipe("sariwang gata", 240, "ml").values_at(*macro_keys)
  end

  test "reopened Filipino recipes require every ingredient including cooking oil" do
    ingredients = [
      [ "pechay", 150, "g" ], [ "bawang", 2, "butil" ], [ "sibuyas", 25, "g" ],
      [ "patis", 1, "tsp" ], [ "cooked white rice", 150, "g" ]
    ]
    Rails.application.credentials.stub(:nutritionix, nil) do
      [ "canola oil", "cooking oil" ].each do |oil|
        lines = (ingredients + [ [ oil, 1, "tsp" ] ]).map do |name, quantity, unit|
          { ingredient_name: name, quantity: quantity, unit: unit }
        end
        post "/api/v1/recipes", params: { recipe: { title: "Ginisang pechay", instructions: "Saute", recipe_ingredients: lines } },
          headers: @headers, as: :json
        assert_response :success
        saved = @user.recipes.find(response.parsed_body.dig("data", "adjusted_recipe", "id"))
        details = recipe_details(saved)
        if oil == "canola oil"
          assert_equal true, details.fetch("nutrition_available")
          assert_equal 273.82, details.fetch("total_calories")
        else
          assert_equal false, details.fetch("nutrition_available")
          assert_equal [ nil ] * 4, details.values_at(*macro_keys)
        end
      end
    end
  end

  test "black pepper weighed in grams needs no assumption about grind" do
    Rails.application.credentials.stub(:nutritionix, nil) do
      macros = create_recipe("black pepper", 1, "g").values_at(*macro_keys)
      assert_equal [ 2.51, 0.1, 0.64, 0.03 ], macros
      assert_equal macros, create_recipe("ground black pepper", 1, "g").values_at(*macro_keys)
      assert_equal macros, create_recipe("whole black pepper", 1, "g").values_at(*macro_keys)
    end
  end

  test "captured kitchen units match the corresponding edible weights" do
    [ [ "canola oil", 10, "ml", 9 ], [ "tomato", 1, "medium", 123 ],
      [ "salt", 1, "tsp", 6 ] ].each do |name, amount, unit, grams|
      measured = create_recipe(name, amount, unit)
      line = @user.recipes.find(measured.fetch("id")).recipe_ingredients.sole
      assert_equal grams, line.nutrition_measure&.fetch("grams"), name
      assert_equal create_recipe(name, grams, "g").values_at(*macro_keys), measured.values_at(*macro_keys)
    end
    assert_equal [ 86, 1.57, 20.12, 0.05 ], create_recipe("sweet potato", 100, "g").values_at(*macro_keys)
  end

  test "ambiguous food, mixed dishes and unsupported measures never inherit a partial match" do
    Rails.application.credentials.stub(:nutritionix, nil) do
      [ [ "kanin", "g" ], [ "itlog", "eggs" ], [ "munggo", "g" ], [ "ginisang munggo", "g" ],
        [ "fried bangus", "g" ], [ "bawang at sibuyas", "g" ], [ "kangkong", "cup" ],
        [ "saging na saba", "g" ], [ "tuyo", "g" ], [ "patis", "cup" ],
        [ "sayote", "piraso" ], [ "hita ng manok", "g" ], [ "white rice", "cup" ],
        [ "calamansi juice", "g" ], [ "fried minced garlic", "g" ], [ "cooking oil", "ml" ],
        [ "salt", "pinch" ], [ "diced tomato", "medium" ], [ "oil", "ml" ],
        [ "black pepper", "tsp" ], [ "pepper", "g" ],
        [ "sweet potato", "cup" ], [ "fried sweet potato", "g" ],
        [ "bangus (fried)", "g" ], [ "pechay, cooked", "g" ] ].each do |name, unit|
        details = create_recipe(name, 1, unit)
        assert_equal false, details.fetch("nutrition_available"), name
        assert_nil details.fetch("total_calories"), name
      end
    end
  end

  private

  def seed_incorrect_profile(name)
    Ingredient.create!(ingredient_name: name, serving_weight_grams: 1,
      calories_per_gram: 9, protein_per_gram: 0, carbs_per_gram: 0, fat_per_gram: 1)
  end

  def create_recipe(name, quantity, unit)
    post "/api/v1/recipes", params: recipe_payload(name, quantity, unit), headers: @headers, as: :json
    assert_response :success
    response.parsed_body.fetch("data").fetch("adjusted_recipe")
  end

  def recipe_payload(name, quantity, unit)
    { recipe: { title: "New recipe", instructions: "Cook",
      recipe_ingredients: [ { ingredient_name: name, quantity: quantity, unit: unit } ] } }
  end

  def recipe_details(recipe)
    get "/api/v1/recipes/#{recipe.id}", headers: @headers
    assert_response :success
    response.parsed_body.dig("data", "recipe")
  end

  def macro_keys
    %w[total_calories total_protein total_carbs total_fat]
  end

  def diary_path
    "/api/v1/users/#{@user.id}/meal_logs"
  end

  def plans_path
    "/api/v1/users/#{@user.id}/meal_plans"
  end

  def with_reply(payload, substitute: false)
    ai = Object.new
    ai.define_singleton_method(:generate_meal_plan) do |prompt, **|
      substitute && prompt.include?("Suggest one practical substitute") ? "" : payload.to_json
    end
    HTTParty.stub(:post, ->(*) { flunk "Known reference lines should not call Nutritionix" }) do
      OpenaiService.stub(:new, ai) { yield }
    end
  end

  def assert_no_snapshot(meals)
    meals.each do |meal|
      meal.fetch("recipe").fetch("recipe_ingredients").each do |line|
        refute line.key?("nutrition_measure")
      end
    end
  end
end
