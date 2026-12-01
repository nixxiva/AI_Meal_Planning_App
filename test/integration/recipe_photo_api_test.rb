require "test_helper"
require "base64"
require "minitest/mock"

class RecipePhotoApiTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  IMAGE = Base64.strict_decode64(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  ).freeze

  setup do
    @owner = create_user("owner")
    @other_user = create_user("reader")
    @recipe = @owner.recipes.create!(title: "Breakfast rice bowl", instructions: "Cook the rice.")
    ingredient = Ingredient.create!(ingredient_name: "rice")
    @recipe.recipe_ingredients.create!(ingredient: ingredient, quantity: 100, unit: "g")
    @plan = plan_with(@owner, @recipe)
    @plan_path = "/api/v1/users/#{@owner.id}/meal_plans"
    @recipe_path = "/api/v1/recipes/#{@recipe.id}"
    @photo_path = "#{@recipe_path}/photo"
  end

  teardown do
    @stored_blob&.service&.delete(@stored_blob.key)
  end

  test "generate and saved-plan responses expose the same photo without requesting any substitutions" do
    photo = RecipePhoto.create!(recipe: @recipe)
    generator = Object.new
    generator.define_singleton_method(:generate_1_day_plan) { @test_plan }
    generator.instance_variable_set(:@test_plan, @plan)
    MealPlanGeneratorService.stub(:new, generator) do
      RecipeSuggestionService.stub(:new, ->(*) { flunk "Generate should not request a swap" }) do
        post "#{@plan_path}/generate", headers: auth_headers(@owner), as: :json
      end
    end

    assert_response :ok
    recipe = response.parsed_body.fetch("meal_plan_recipes").sole.fetch("recipe")
    assert_equal({ "status" => "pending" }, recipe.fetch("photo"))
    ingredient = recipe.fetch("recipe_ingredients").sole
    assert_equal false, ingredient.fetch("from_pantry")
    assert_nil ingredient.fetch("substitute")
    assert_equal "short", ingredient.dig("pantry_preview", "status")

    get "#{@plan_path}/#{@plan.id}", headers: auth_headers(@owner)
    assert_response :ok
    recipe = response.parsed_body.fetch("data").fetch("meal_plan_recipes").sole.fetch("recipe")
    assert_equal({ "status" => "pending" }, recipe.fetch("photo"))
    assert_equal ingredient.fetch("pantry_preview"), recipe.fetch("recipe_ingredients").sole.fetch("pantry_preview")
    refute recipe.fetch("recipe_ingredients").sole.key?("substitute")

    photo.update!(status: :failed)
    get @plan_path, headers: auth_headers(@owner)
    assert_response :ok
    recipe = response.parsed_body.sole.fetch("meal_plan_recipes").sole.fetch("recipe")
    assert_equal({ "status" => "failed" }, recipe.fetch("photo"))
  end

  test "a ready photo returns private bytes to its recipe owner" do
    publish_photo

    get @recipe_path, headers: auth_headers(@owner)
    assert_response :ok
    assert_equal({ "status" => "ready", "url" => @photo_path }, response.parsed_body.dig("data", "recipe", "photo"))

    get @photo_path, headers: auth_headers(@owner)
    assert_response :ok
    assert_equal "image/png", response.media_type
    assert_equal IMAGE, response.body.b
    assert_includes response.headers.fetch("Cache-Control"), "private"
    assert_includes response.headers.fetch("Cache-Control"), "no-store"
  end

  test "an authenticated user cannot see a linked recipe's photo or download its bytes" do
    publish_photo
    linked_plan = plan_with(@other_user, @recipe)

    get "/api/v1/users/#{@other_user.id}/meal_plans/#{linked_plan.id}", headers: auth_headers(@other_user)
    assert_response :ok
    recipe = response.parsed_body.fetch("data").fetch("meal_plan_recipes").sole.fetch("recipe")
    assert_equal @recipe.id, recipe.fetch("id")
    assert_equal({ "status" => "unavailable" }, recipe.fetch("photo"))

    get @recipe_path, headers: auth_headers(@other_user)
    assert_response :ok
    assert_equal({ "status" => "unavailable" }, response.parsed_body.dig("data", "recipe", "photo"))

    get @photo_path, headers: auth_headers(@other_user)
    assert_response :not_found

    get @photo_path
    assert_response :unauthorized
  end

  test "missing bytes and a later ingredient edit render the photo unavailable" do
    publish_photo
    @stored_blob.service.delete(@stored_blob.key)

    get @photo_path, headers: auth_headers(@owner)
    assert_response :not_found

    @recipe.recipe_ingredients.sole.update!(quantity: 200)
    get @recipe_path, headers: auth_headers(@owner)
    assert_response :ok
    assert_equal({ "status" => "unavailable" }, response.parsed_body.dig("data", "recipe", "photo"))
  end

  private

  def create_user(label)
    User.new(email: "photo-#{label}@example.test", password: "password123",
      first_name: "Meal", last_name: label, role: "member").tap do |user|
      user.skip_confirmation!
      user.save!
    end
  end

  def plan_with(user, recipe)
    user.meal_plans.create!(start_date: Date.current, end_date: Date.current).tap do |plan|
      plan.meal_plan_recipes.create!(recipe: recipe, meal_type: :breakfast)
    end
  end

  def publish_photo
    photo = RecipePhoto.create!(recipe: @recipe)
    @stored_blob = ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new(IMAGE), filename: "breakfast.png", content_type: "image/png", identify: false
    )
    photo.image.attach(@stored_blob)
    photo.update!(status: :ready)
  end

  def auth_headers(user)
    token = JWT.encode({ sub: user.id.to_s, jti: user.jti, scp: "api_v1_user", exp: 1.hour.from_now.to_i },
      Rails.application.credentials.devise_jwt_secret_key!, "HS256")
    { "Authorization" => "Bearer #{token}" }
  end
end
