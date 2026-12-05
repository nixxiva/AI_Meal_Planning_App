require "test_helper"

class DayplateRecipeVisibilityTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  setup do
    @member = create_member("member")
    @other = create_member("other")
    @plan = @member.meal_plans.create!(start_date: Date.current, end_date: Date.current)
    @owned = @member.recipes.create!(title: "My bowl", instructions: "Stir and serve.")
    @foreign = @other.recipes.create!(title: "Private bowl", instructions: "Private instructions.")
    @plans_path = "/api/v1/users/#{@member.id}/meal_plans"
  end

  test "a member can view their recipe but cannot view another member's recipe" do
    get "/api/v1/recipes/#{@owned.id}", headers: auth_headers(@member), as: :json
    assert_response :ok
    assert_equal @owned.id, response.parsed_body.dig("data", "recipe", "id")

    get "/api/v1/recipes/#{@foreign.id}", headers: auth_headers(@member), as: :json
    assert_response :not_found
    refute_includes response.body, @foreign.title
  end

  test "new plan links must point to recipes owned by the plan owner" do
    path = "#{@plans_path}/#{@plan.id}/meal_plan_recipes"
    assert_no_difference "MealPlanRecipe.count" do
      post path, params: { meal_plan_recipe: { recipe_id: @foreign.id } }, headers: auth_headers(@member), as: :json
      assert_response :not_found
    end

    assert_difference "MealPlanRecipe.count", 1 do
      post path, params: { meal_plan_recipe: { recipe_id: @owned.id } }, headers: auth_headers(@member), as: :json
      assert_response :created
      assert_equal @owned.id, response.parsed_body.dig("data", "recipe_id")
    end
  end

  test "saved plan reads retain a foreign slot without revealing or consuming its recipe" do
    foreign_link = @plan.meal_plan_recipes.create!(recipe: @foreign, meal_type: :breakfast)
    owned_link = @plan.meal_plan_recipes.create!(recipe: @owned, meal_type: :lunch)
    ingredient = Ingredient.create!(ingredient_name: "rice")
    [ @owned, @foreign ].each do |recipe|
      recipe.recipe_ingredients.create!(ingredient: ingredient, quantity: 50, unit: "g")
    end
    stock = @member.pantry_items.create!(ingredient: ingredient, name: "rice", quantity: 50, unit: "g")
    hidden = { "id" => foreign_link.id, "meal_type" => "breakfast", "recipe" => nil, "recipe_unavailable" => true }

    get "#{@plans_path}/#{@plan.id}", headers: auth_headers(@member), as: :json
    assert_response :ok
    meals = response.parsed_body.fetch("data").fetch("meal_plan_recipes").index_by { |row| row.fetch("id") }
    assert_equal hidden, meals.fetch(foreign_link.id)
    rows = meals.fetch(owned_link.id).fetch("recipe").fetch("recipe_ingredients")
    assert_equal "covered", rows.sole.dig("pantry_preview", "status")

    get @plans_path, headers: auth_headers(@member), as: :json
    assert_response :ok
    meals = response.parsed_body.sole.fetch("meal_plan_recipes").index_by { |row| row.fetch("id") }
    assert_equal hidden, meals.fetch(foreign_link.id)
    assert_equal @owned.id, meals.fetch(owned_link.id).dig("recipe", "id")
    assert_equal @foreign.id, foreign_link.reload.recipe_id
    assert_equal 50.0, stock.reload.quantity
  end

  private

  def create_member(label)
    User.new(email: "visibility-#{label}@example.test", password: "isolated-password", role: "member",
      first_name: "Dayplate", last_name: "Member").tap do |user|
      user.skip_confirmation!
      user.save!
    end
  end

  def auth_headers(user)
    token = JWT.encode({ sub: user.id.to_s, jti: user.jti, scp: "user", exp: 1.hour.from_now.to_i },
      Rails.application.credentials.devise_jwt_secret_key!, "HS256")
    { "Authorization" => "Bearer #{token}" }
  end
end
