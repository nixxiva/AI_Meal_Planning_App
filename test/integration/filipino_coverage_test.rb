require "test_helper"
require "minitest/mock"

class FilipinoCoverageTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  # Original three-day sample: 46/65 matched lines and 3/9 complete recipes.
  # Each row gives the name, quantity, unit and expected USDA FDC ID (nil when unresolved).
  MENU = {
    "Sinangag at pritong itlog" => [
      [ "malamig na kanin", 1, "tasa", nil ],
      [ "bawang", 3, "butil", 169230 ],
      [ "mantika", 2, "kutsarita", nil ],
      [ "itlog", 1, "piraso", nil ],
      [ "asin", 0.125, "kutsarita", 173468 ]
    ],
    "Chicken adobo na may kanin" => [
      [ "hita ng manok", 150, "g", nil ],
      [ "bawang", 3, "butil", 169230 ],
      [ "toyo", 1, "kutsara", 2342917 ],
      [ "suka", 1, "kutsara", 2344845 ],
      [ "tubig", 0.25, "tasa", 173647 ],
      [ "laurel", 1, "dahon", nil ],
      [ "pamintang buo", 0.25, "kutsarita", 170931 ],
      [ "mantika", 1, "kutsarita", nil ],
      [ "kanin", 1, "tasa", nil ]
    ],
    "Tinolang manok na may kanin" => [
      [ "hita ng manok", 150, "g", nil ],
      [ "sayote", 0.5, "piraso", nil ],
      [ "dahon ng malunggay", 0.5, "tasa", nil ],
      [ "hiniwang luya", 1, "kutsara", nil ],
      [ "bawang", 2, "butil", 169230 ],
      [ "sibuyas", 0.25, "piraso", nil ],
      [ "patis", 1, "kutsarita", 174531 ],
      [ "mantika", 1, "kutsarita", nil ],
      [ "tubig", 1.5, "tasa", 173647 ],
      [ "kanin", 1, "tasa", nil ]
    ],
    "Banana oatmeal" => [
      [ "dry rolled oats", 45, "g", 173904 ],
      [ "low-fat milk", 150, "ml", 2340764 ],
      [ "water", 100, "ml", 173647 ],
      [ "peeled ripe banana", 90, "g", 173944 ],
      [ "brown sugar", 5, "g", 168833 ],
      [ "ground cinnamon", 0.5, "g", 171320 ]
    ],
    "Sinigang na bangus" => [
      [ "raw boneless bangus fillet", 130, "g", 173675 ],
      [ "water", 350, "ml", 173647 ],
      [ "seedless tamarind pulp", 20, "g", nil ],
      [ "ripe tomato", 60, "g", 170457 ],
      [ "red onion", 30, "g", 790577 ],
      [ "peeled labanos", 40, "g", 168451 ],
      [ "sitaw", 35, "g", 169222 ],
      [ "kangkong leaves", 40, "g", 169301 ],
      [ "siling haba", 5, "g", nil ],
      [ "patis", 5, "ml", 174531 ],
      [ "cooked white rice", 150, "g", 2343892 ]
    ],
    "Ginisang munggo" => [
      [ "dry mung beans", 50, "g", 174256 ],
      [ "water", 350, "ml", 173647 ],
      [ "cooking oil", 5, "ml", nil ],
      [ "minced garlic", 6, "g", 169230 ],
      [ "chopped onion", 25, "g", 170000 ],
      [ "diced tomato", 60, "g", 170457 ],
      [ "raw pork belly", 40, "g", 167812 ],
      [ "malunggay leaves", 20, "g", 168416 ],
      [ "fish sauce", 5, "ml", 174531 ],
      [ "ground black pepper", 0.5, "g", 170931 ],
      [ "cooked white rice", 120, "g", 2343892 ]
    ],
    "Itlog at saging" => [
      [ "large hard boiled egg", 1, "egg", 173424 ],
      [ "saging", 100, "g", 173944 ]
    ],
    "Inihaw na bangus at ensalada" => [
      [ "inihaw na bangus", 130, "g", 171995 ],
      [ "kamatis", 80, "g", 170457 ],
      [ "sibuyas", 20, "g", 170000 ],
      [ "calamansi juice", 1, "tbsp", nil ],
      [ "cooked white rice", 150, "g", 2343892 ]
    ],
    "Ginisang pechay" => [
      [ "pechay", 150, "g", 170390 ],
      [ "bawang", 2, "butil", 169230 ],
      [ "sibuyas", 25, "g", 170000 ],
      [ "canola oil", 1, "tsp", 172336 ],
      [ "patis", 1, "tsp", 174531 ],
      [ "cooked white rice", 150, "g", 2343892 ]
    ]
  }.freeze

  ADDITIONAL_DAY = {
    "Tortang talong" => [
      [ "talong", 160, "g", 169228 ],
      [ "large raw egg", 1, "egg", 171287 ],
      [ "sibuyas", 20, "g", 170000 ],
      [ "canola oil", 1, "tsp", 172336 ],
      [ "asin", 0.125, "tsp", 173468 ],
      [ "cooked white rice", 100, "g", 2343892 ]
    ],
    "Inihaw na tilapia at ensaladang kamatis" => [
      [ "inihaw na tilapia", 130, "g", 175177 ],
      [ "kamatis", 100, "g", 170457 ],
      [ "sibuyas", 20, "g", 170000 ],
      [ "suka", 1, "tbsp", 2344845 ],
      [ "cooked white rice", 150, "g", 2343892 ]
    ],
    "Ginataang kalabasa at sitaw" => [
      [ "kalabasa", 120, "g", nil ],
      [ "sitaw", 70, "g", 169222 ],
      [ "sariwang gata", 80, "ml", 170172 ],
      [ "bawang", 2, "butil", 169230 ],
      [ "sibuyas", 20, "g", 170000 ],
      [ "luya", 5, "g", 169231 ],
      [ "patis", 1, "tsp", 174531 ],
      [ "cooked white rice", 120, "g", 2343892 ]
    ]
  }.freeze

  EXPECTED_TOTALS = {
    "Banana oatmeal" => [ 336.46, 12.08, 64.23, 4.69 ],
    "Itlog at saging" => [ 166.50, 7.38, 23.40, 5.64 ],
    "Ginisang pechay" => [ 273.82, 7.22, 49.79, 5.28 ],
    "Tortang talong" => [ 288.28, 10.74, 39.63, 9.84 ],
    "Inihaw na tilapia at ensaladang kamatis" => [ 389.05, 39.10, 47.88, 4.09 ],
    "Ginisang munggo with canola" => [ 621.18, 22.29, 73.74, 27.09 ]
  }.freeze

  setup do
    @user = User.new(allergy_status: "none", email: "filipino-coverage@example.test", password: "password123",
      first_name: "Verified", last_name: "Measurements", role: "member")
    @user.skip_confirmation!
    @user.save!
    token = JWT.encode({ sub: @user.id.to_s, jti: @user.jti, scp: "user", exp: 1.hour.from_now.to_i },
      Rails.application.credentials.devise_jwt_secret_key!, "HS256")
    @headers = { "Authorization" => "Bearer #{token}" }
    @plans_path = "/api/v1/users/#{@user.id}/meal_plans"
  end

  test "reopened Filipino plans retain the expected USDA matches and complete recipe totals" do
    offline { MENU.each_slice(3) { |day| check_day(day.to_h, historical: true) } }
  end

  test "additional Filipino meals use the same matching rules" do
    offline { check_day(ADDITIONAL_DAY) }
  end

  test "six captured AI plans retain exact food matches and never show partial totals" do
    plans = captured_plans
    assert_equal 6, plans.size
    pechay = [ 171.51, 8.10, 4.19, 13.98 ]
    totals = {
      [ 0, "lunch" ] => pechay, [ 1, "lunch" ] => pechay,
      [ 5, "dinner" ] => [ 331.80, 19.82, 11.12, 25.38 ]
    }
    offline do
      plans.each_with_index do |reply, index|
        each_saved_meal(reply, historical: true) do |recipe, meal|
          check_ingredients(recipe, expected_rows(meal))
          check_totals(recipe, totals[[ index, meal.fetch(:meal_type) ]])
        end
      end
    end
  end

  test "repeating each captured day without correcting its ambiguities saves nothing" do
    offline do
      captured_plans.each do |reply|
        assert_no_difference %w[MealPlan.count Recipe.count MealPlanRecipe.count Ingredient.count RecipeIngredient.count RecipePhoto.count] do
          generate(reply, reply)
        end
        assert_response :unprocessable_entity
        assert_equal "Could not validate all three meals. No plan was saved.", response.parsed_body.fetch("error")
      end
    end
  end

  test "six simulated corrections reopen with 74 matched lines and 18 complete meals" do
    offline do
      assert_difference({ "MealPlan.count" => 6, "Recipe.count" => 18, "RecipeIngredient.count" => 74 }) do
        captured_plans.each do |reply|
          each_saved_meal(simulated_correction(reply), first_attempt: reply) do |recipe, meal|
            rows = expected_rows(meal)
            assert rows.all?(&:last), recipe.title
            check_ingredients(recipe, rows)
            get "/api/v1/recipes/#{recipe.id}", headers: @headers
            assert_response :success
            details = response.parsed_body.fetch("data").fetch("recipe")
            assert_equal true, details.fetch("nutrition_available"), recipe.title
            %w[total_calories total_protein total_carbs total_fat].each do |key|
              assert_kind_of Numeric, details.fetch(key)
            end
          end
        end
      end
    end
  end

  test "explicit canola option completes munggo without assigning a type to generic oil" do
    rows = MENU.fetch("Ginisang munggo").map do |row|
      row.first == "cooking oil" ? [ "canola oil", 1, "tsp", 172336 ] : row
    end
    ingredients = rows.map { |name, quantity, unit, _| { ingredient_name: name, quantity: quantity, unit: unit } }
    offline do
      post "/api/v1/recipes", params: { recipe: { title: "Ginisang munggo with canola", instructions: "Cook",
        recipe_ingredients: ingredients } }, headers: @headers, as: :json
      assert_response :success
      recipe = @user.recipes.find(response.parsed_body.dig("data", "adjusted_recipe", "id"))
      check_ingredients(recipe, rows)
      check_totals(recipe)
    end
  end

  private

  def captured_plans
    JSON.parse(file_fixture("filipino_ai_meals.json").read, symbolize_names: true)
  end

  # New recipe choices for a simulated second reply only. No pinch conversion,
  # pantry inference or claim that the original provider selected these foods.
  def simulated_correction(reply)
    reply.deep_dup.each do |meal|
      recipe = meal.fetch(:recipe)
      recipe[:ingredients] = recipe.fetch(:ingredients).flat_map do |item|
        case item.fetch(:name)
        when "bangus"
          item.merge(name: meal[:meal_type] == "breakfast" ? "grilled bangus" : "raw boneless bangus fillet")
        when "munggo" then item.merge(name: "dry mung beans")
        when "oil", "cooking oil" then item.merge(name: "canola oil")
        when "rice" then item.merge(name: "cooked white rice")
        when "egg" then item.merge(name: "large raw egg", unit: "egg")
        when "salt" then item[:unit] == "pinch" ? { name: "salt", quantity: 0.5, unit: "g" } : item
        when "mixed vegetables"
          recipe[:steps] = [ "Stir-fry sliced carrot and sitaw in canola oil until tender. Season with salt." ]
          [ { name: "carrot", quantity: 80, unit: "g" }, { name: "sitaw", quantity: 70, unit: "g" } ]
        when "chicken breast"
          recipe[:title] = recipe[:title].sub("Grilled", "Roasted")
          tomato = recipe[:ingredients].any? { |i| i[:name] == "cooking oil" } ? "Saute tomato in canola oil." : "Slice the tomato."
          recipe[:steps] = [ tomato, "Serve roasted chicken breast over cooked white rice with the tomato." ]
          item.merge(name: "roasted boneless skinless chicken breast")
        else item
        end
      end
    end
  end

  def expected_rows(meal)
    meal.dig(:recipe, :ingredients).map do |item|
      name, quantity, unit = item.values_at(:name, :quantity, :unit)
      [ name, quantity, unit, captured_food_id(name, unit) ]
    end
  end

  def captured_food_id(name, unit)
    return nil if name == "salt" && unit == "pinch"

    {
      "grilled bangus" => 171995, "raw boneless bangus fillet" => 173675,
      "dry mung beans" => 174256, "roasted boneless skinless chicken breast" => 171477,
      "carrot" => 170393, "sitaw" => 169222,
      "cooked white rice" => 2343892, "canola oil" => 172336, "bawang" => 169230,
      "large raw egg" => 171287, "pechay" => 170390, "water" => 173647,
      "salt" => 173468, "tomato" => 170457, "sweet potato" => 168482, "okra" => 169260,
      "raw tilapia" => 175176, "ampalaya" => 168393, "sariwang gata" => 170172
    }[name]
  end

  def offline(&block)
    Rails.application.credentials.stub(:nutritionix, nil) do
      HTTParty.stub(:post, ->(*) { flunk "Unexpected external request" }) { block.call }
    end
  end

  def check_day(day, historical: false)
    reply = day.zip(%w[breakfast lunch dinner]).map do |(title, rows), type|
      ingredients = rows.map { |name, quantity, unit, _| { name: name, quantity: quantity, unit: unit } }
      { meal_type: type, recipe: { title: title, steps: [ "Prepare and serve" ], ingredients: ingredients } }
    end
    each_saved_meal(reply, historical: historical) do |recipe, _|
      check_ingredients(recipe, day.fetch(recipe.title))
      check_totals(recipe)
    end
  end

  def generate(*replies)
    calls = 0
    ai = Object.new
    ai.define_singleton_method(:generate_meal_plan) do |*, **|
      calls += 1
      replies.fetch(calls - 1).to_json
    end
    OpenaiService.stub(:new, ai) do
      post "#{@plans_path}/generate", headers: @headers, as: :json
    end
    assert_equal replies.size, calls, response.body
  end

  def each_saved_meal(reply, historical: false, first_attempt: nil)
    plan_id = if historical
      # Seed pre-validation recipes without asking Generate to accept them today.
      MealPlanGeneratorService.new(@user).send(:create_meal_plan_in_db, reply.map(&:deep_stringify_keys)).id
    else
      generate(*[ first_attempt, reply ].compact)
      assert_response :success, response.body
      response.parsed_body.fetch("id")
    end
    get "#{@plans_path}/#{plan_id}", headers: @headers
    assert_response :success
    meals = response.parsed_body.fetch("data").fetch("meal_plan_recipes")
    assert_equal 3, meals.size
    reply.each do |expected|
      meal = meals.find { |row| row.fetch("meal_type") == expected.fetch(:meal_type) }
      recipe = @user.recipes.find(meal.fetch("recipe").fetch("id"))
      assert_equal expected.dig(:recipe, :title), recipe.title
      yield recipe, expected
    end
  end

  def check_ingredients(recipe, rows)
    lines = recipe.recipe_ingredients.includes(:ingredient)
    assert_equal rows.size, lines.size
    by_name = lines.index_by { |line| line.ingredient.ingredient_name }
    rows.each do |name, quantity, unit, fdc_id|
      line = by_name.fetch(name)
      label = "#{recipe.title} / #{name}"
      assert_equal [ quantity, unit ], [ Float(line.quantity), line.unit ], label
      if fdc_id
        assert_match(/FDC #{fdc_id}\z/, line.nutrition_measure&.fetch("source"), label)
      else
        assert_nil line.nutrition_measure, label
      end
    end
  end

  def check_totals(recipe, expected = EXPECTED_TOTALS[recipe.title])
    get "/api/v1/recipes/#{recipe.id}", headers: @headers
    assert_response :success
    details = response.parsed_body.fetch("data").fetch("recipe")
    assert_equal !expected.nil?, details.fetch("nutrition_available"), recipe.title
    actual = %w[total_calories total_protein total_carbs total_fat].map { |key| details.fetch(key) }
    assert_equal expected || [ nil ] * 4, actual, recipe.title
  end
end
