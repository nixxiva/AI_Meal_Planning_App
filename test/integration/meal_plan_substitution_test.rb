require "test_helper"
require "minitest/mock"

class MealPlanSubstitutionTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  setup do
    @user = User.new(allergy_status: "none", email: "substitutions@example.test", password: "password123",
      first_name: "Meal", last_name: "Planner", role: "member")
    @user.skip_confirmation!
    @user.save!
    @rice = Ingredient.create!(ingredient_name: "cooked white rice", calories_per_gram: 1,
      protein_per_gram: 0, fat_per_gram: 0, carbs_per_gram: 1, serving_weight_grams: 100)
    NutritionService.stub(:new, nutrition_stub) do
      @user.pantry_items.create!(name: " Cooked white rice ", quantity: 100, unit: "g", ingredient: @rice)
    end
  end

  test "generation returns three saved meals and compatible fields without requesting substitutions" do
    assert_difference "@user.meal_plans.count", 1 do
      generate_plan
    end
    assert_response :success
    assert_equal %w[breakfast dinner lunch], response.parsed_body.fetch("meal_plan_recipes").pluck("meal_type").sort
    assert_equal 1, @generation_prompts.length

    response_ingredients.each do |ingredient|
      assert_equal ingredient.dig("ingredient", "ingredient_name") == "cooked white rice", ingredient.fetch("from_pantry")
      assert_nil ingredient.fetch("substitute")
      assert_includes %w[covered short], ingredient.dig("pantry_preview", "status")
    end
  end

  test "saved plans stay readable but no longer offer swaps during allergy review" do
    generate_plan
    assert_response :success
    plan = @user.meal_plans.sole
    [ true, false ].each do |reviewed|
      @user.update!(allergy_status: "needs_review") unless reviewed
      get "/api/v1/users/#{@user.id}/meal_plans/#{plan.id}", headers: auth_headers
      assert_response :success
      shortages = response_ingredients(response.parsed_body.fetch("data")).filter_map do |item|
        preview = item.fetch("pantry_preview")
        preview if preview["status"] == "short"
      end
      assert_not_empty shortages
      shortages.each { |preview| assert_equal reviewed, preview.fetch("can_request_swap") }
    end
  end

  test "a response failure after generation leaves one complete day that can be reopened" do
    failed_response = ->(*) { raise "Simulated response rendering failure" }
    assert_difference "@user.meal_plans.count", 1 do
      RecipePhotoSerializer.stub(:new, failed_response) do
        generate_plan
        assert_response :unprocessable_entity
      end
    end

    saved = @user.meal_plans.sole
    path = "/api/v1/users/#{@user.id}/meal_plans"
    get path, headers: auth_headers
    assert_response :ok
    assert_equal [ saved.id ], response.parsed_body.pluck("id")

    get "#{path}/#{saved.id}", headers: auth_headers
    assert_response :ok
    meals = response.parsed_body.dig("data", "meal_plan_recipes")
    assert_equal %w[breakfast dinner lunch], meals.pluck("meal_type").sort
    assert_equal [ "1. Cook" ], meals.map { |meal| meal.dig("recipe", "instructions") }.uniq
  end

  test "viewing a saved plan returns named meals and nested ingredients without provider work" do
    generate_plan
    assert_response :success
    plan = response.parsed_body
    path = "/api/v1/users/#{@user.id}/meal_plans"
    no_provider = ->(*) { flunk "Reading a saved plan should not request suggestions" }
    RecipeSuggestionService.stub(:new, no_provider) do
      get "#{path}/#{plan.fetch("id")}", headers: auth_headers
      assert_response :success
      shown_meals = response.parsed_body.fetch("data").fetch("meal_plan_recipes")

      get path, headers: auth_headers
      assert_response :success
      listed_meals = response.parsed_body.sole.fetch("meal_plan_recipes")
      shown_meals.each do |meal|
        meal.fetch("recipe").fetch("recipe_ingredients").each do |row|
          assert row.delete("pantry_preview")
        end
      end
      assert_equal shown_meals, listed_meals
      assert_equal %w[breakfast dinner lunch], shown_meals.pluck("meal_type").sort
      assert_equal [ "carrot", "cooked white rice" ], shown_meals.first.dig("recipe", "recipe_ingredients").map { |row| row.dig("ingredient", "ingredient_name") }.sort
    end
  end

  test "pantry amounts guide the whole plan without changing inventory" do
    @user.pantry_items.create!(name: "Cooked white rice", quantity: 0.5, unit: "cup", ingredient: @rice)
    @user.pantry_items.create!(name: "Lentils", unit: "g", ingredient: @rice)
    @user.pantry_items.create!(name: "Beans", quantity: 2, ingredient: @rice)
    @user.pantry_items.create!(name: "Spinach", quantity: 2, unit: "handfuls", ingredient: @rice)
    @user.pantry_items.create!(name: "Onions", quantity: -1, unit: "pieces", ingredient: @rice)
    @user.pantry_items.create!(name: "Pasta", quantity: Float::INFINITY, unit: "g", ingredient: @rice)
    inventory = @user.pantry_items.order(:id).map(&:attributes)

    generate_plan
    assert_response :success

    guidance = pantry_guidance
    assert_includes guidance, { "name" => "Cooked white rice", "quantity" => 100, "unit" => "g" }
    assert_includes guidance, { "name" => "Cooked white rice", "quantity" => 0.5, "unit" => "cup" }
    %w[Lentils Beans Spinach Onions Pasta].each do |name|
      assert_includes guidance, { "name" => name, "quantity" => nil, "unit" => nil }
    end
    assert_match(/guidance only/, @generation_prompts.sole)
    assert_match(/across all meals/, @generation_prompts.sole)

    rice_lines = response_ingredients.select { |row| row.dig("ingredient", "ingredient_name") == "cooked white rice" }
    assert_equal 150, rice_lines.sum { |row| row.fetch("quantity").to_f }
    assert rice_lines.all? { |row| row.fetch("from_pantry") && row.fetch("substitute").nil? }
    assert_equal inventory, @user.pantry_items.reload.order(:id).map(&:attributes)
  end

  test "reopening checks all meals again using the current pantry" do
    generate_plan
    assert_response :success
    plan = response.parsed_body
    assert_equal %w[covered covered short], rice_previews(plan).map { |preview| preview.fetch("status") }

    pantry = @user.pantry_items.sole
    assert_equal 100, pantry.reload.quantity
    pantry.update!(quantity: 50)
    no_provider = ->(*) { flunk "Reading a saved plan should not call the provider" }
    OpenaiService.stub(:new, no_provider) do
      get "/api/v1/users/#{@user.id}/meal_plans/#{plan.fetch("id")}", headers: auth_headers
      assert_response :ok
    end

    preview = rice_previews(response.parsed_body.fetch("data"))
    assert_equal %w[covered short short], preview.map { |row| row.fetch("status") }
    assert_equal [ "50", "50" ], preview.drop(1).map { |row| row.fetch("missing_quantity") }
    assert_equal 50, pantry.reload.quantity
  end

  test "generic pantry names stay separate from precise recipe choices without changing stock" do
    @user.pantry_items.create!(name: "rice", quantity: 1, unit: "cup", ingredient: @rice)
    fish = Ingredient.create!(ingredient_name: "bangus")
    @user.pantry_items.create!(name: "bangus", quantity: 150, unit: "g", ingredient: fish)
    before = @user.pantry_items.order(:id).map(&:attributes)
    generate_plan
    assert_response :success
    assert_equal [ "Cooked white rice" ], pantry_guidance.pluck("name")
    line = @generation_prompts.sole.lines.find { |entry| entry.start_with?("Unspecified pantry items: ") }
    assert_equal [ [ "bangus", 150, "g" ], [ "rice", 1, "cup" ] ],
      JSON.parse(line.delete_prefix("Unspecified pantry items: ")).pluck("name", "quantity", "unit").sort
    assert_equal before, @user.pantry_items.reload.order(:id).map(&:attributes)
  end

  test "empty pantry is sent without guessed stock" do
    @user.pantry_items.delete_all

    generate_plan
    assert_response :success
    assert_empty pantry_guidance
    assert response_ingredients.none? { |row| row.fetch("from_pantry") }
    assert response_ingredients.all? { |row| row.dig("pantry_preview", "status") == "short" }
    assert_equal 3, response.parsed_body.fetch("meal_plan_recipes").size
    assert_empty @user.pantry_items.reload
  end

  test "zero stock reaches the planner as out of stock while missing amounts stay unknown" do
    stock = @user.pantry_items.sole
    patch "/api/v1/users/#{@user.id}/pantry_items/#{stock.id}",
      params: { pantry_item: { quantity: 0 } }, headers: auth_headers, as: :json
    assert_response :ok
    assert_equal 0.0, stock.reload.quantity
    @user.pantry_items.create!(name: "Lentils", unit: "g", ingredient: @rice)
    @user.pantry_items.create!(name: "Beans", quantity: 0, ingredient: @rice)

    generate_plan
    assert_response :success
    guidance = pantry_guidance
    assert_includes guidance, { "name" => "Cooked white rice", "quantity" => 0, "unit" => "g" }
    assert_includes guidance, { "name" => "Beans", "quantity" => 0, "unit" => nil }
    assert_includes guidance, { "name" => "Lentils", "quantity" => nil, "unit" => nil }
    assert_match(/zero quantity.*out of stock/, @generation_prompts.sole)
    assert_equal 0.0, stock.reload.quantity
    rice_lines = response_ingredients.select { |row| row.dig("ingredient", "ingredient_name") == "cooked white rice" }
    assert_equal 3, rice_lines.size
    assert rice_lines.all? { |row| row.fetch("from_pantry") && row.fetch("substitute").nil? }
  end

  private

  def pantry_guidance
    line = @generation_prompts.sole.lines.find { |entry| entry.start_with?("Available pantry items: ") }
    assert_match(/\AAvailable pantry items: \[/, line, "The prompt should send pantry names and amounts as data")
    JSON.parse(line.delete_prefix("Available pantry items: "))
  end

  def generate_plan
    generation_prompts = @generation_prompts = []
    ai = Object.new
    ai.define_singleton_method(:generate_meal_plan) do |prompt, **|
      raise "Generate should only request a meal plan" unless prompt.include?("Create a 1-day meal plan")

      generation_prompts << prompt
      %w[breakfast lunch dinner].map do |meal|
        { "meal_type" => meal, "recipe" => { "title" => "#{meal} bowl", "steps" => [ "Cook" ],
          "ingredients" => [
            { "name" => "cooked white rice", "quantity" => 50, "unit" => "g" },
            { "name" => " CARROT ", "quantity" => 50, "unit" => "g" }
          ] } }
      end.to_json
    end

    OpenaiService.stub(:new, ai) do
      NutritionService.stub(:new, nutrition_stub) do
        RecipeSuggestionService.stub(:new, ->(*) { flunk "Generate should not request a swap" }) do
          post "/api/v1/users/#{@user.id}/meal_plans/generate", headers: auth_headers, as: :json
        end
      end
    end
  end

  def nutrition_stub
    NutritionService.new.tap do |service|
      service.define_singleton_method(:find_or_create_ingredient) do |name, *_amount|
        Ingredient.find_or_create_by!(ingredient_name: name.strip.downcase) do |ingredient|
          ingredient.calories_per_gram = 1
          ingredient.protein_per_gram = 0
          ingredient.fat_per_gram = 0
          ingredient.carbs_per_gram = 1
          ingredient.serving_weight_grams = 100
        end
      end
    end
  end

  def response_ingredients(plan = response.parsed_body)
    plan.fetch("meal_plan_recipes").flat_map do |meal|
      meal.fetch("recipe").fetch("recipe_ingredients")
    end
  end

  def rice_previews(plan)
    plan.fetch("meal_plan_recipes").sort_by { |meal| MealPlanRecipe.meal_types.fetch(meal.fetch("meal_type")) }.map do |meal|
      row = meal.fetch("recipe").fetch("recipe_ingredients").find { |line| line.dig("ingredient", "ingredient_name") == "cooked white rice" }
      row.fetch("pantry_preview")
    end
  end

  def auth_headers
    token = JWT.encode({ sub: @user.id.to_s, jti: @user.jti, scp: "api_v1_user", exp: 1.hour.from_now.to_i },
      Rails.application.credentials.devise_jwt_secret_key!, "HS256")
    { "Authorization" => "Bearer #{token}" }
  end
end
