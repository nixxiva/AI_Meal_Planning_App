require "test_helper"
require "base64"
require "minitest/mock"
require "zlib"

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
    Array(@generated_photo_blobs).each { |blob| blob.service.delete(blob.key) }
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

  test "all three generated meals get a photo without a pilot roster and reopen with their saved images" do
    with_photo_settings(roster: @other_user.id) do
      generate_plan

      assert_response :ok
      generated = response.parsed_body
      assert_equal({ "breakfast" => "pending", "lunch" => "pending", "dinner" => "pending" }, photo_statuses(generated))
      plan = @owner.meal_plans.find(generated.fetch("id"))
      photos = RecipePhoto.where(recipe: plan.recipes).order(:id).to_a
      assert_equal 3, photos.length

      images = %w[breakfast lunch dinner].each_with_index.to_h do |meal_type, index|
        [ "Generated #{meal_type}", square_photo(index + 1) ]
      end
      requests = []
      cloudflare_response = lambda do |prompt|
        recipe_data = JSON.parse(prompt.split("\n\nRecipe data: ", 2).last)
        title = recipe_data.fetch("title")
        requests << title
        Base64.strict_encode64(images.fetch(title))
      end
      service = MealPhotoImageService.new

      MealPhotoImageService.stub(:new, service) do
        begin
          service.stub(:cloudflare_image, cloudflare_response) do
            photos.each { |photo| GenerateRecipePhotoJob.perform_now(photo.id) }
            GenerateRecipePhotoJob.perform_now(photos.first.id)
          end

          get "#{@plan_path}/#{plan.id}", headers: auth_headers(@owner)
          assert_response :ok
          saved = response.parsed_body.fetch("data")
          assert_equal({ "breakfast" => "ready", "lunch" => "ready", "dinner" => "ready" }, photo_statuses(saved))
          saved.fetch("meal_plan_recipes").each do |meal|
            recipe = meal.fetch("recipe")
            path = recipe.fetch("photo").fetch("url")
            assert_equal "/api/v1/recipes/#{recipe.fetch('id')}/photo", path
            get path, headers: auth_headers(@owner)
            assert_response :ok
            assert_equal images.fetch("Generated #{meal.fetch('meal_type')}"), response.body.b
          end
        ensure
          @generated_photo_blobs = photos.filter_map { |photo| photo.reload.image.blob }
        end
      end

      assert_equal [ "Generated breakfast", "Generated dinner", "Generated lunch" ], requests.sort
      assert_equal photos.map(&:id), RecipePhoto.where(recipe: plan.recipes).order(:id).ids
      assert_nil @recipe.reload.recipe_photo
    end
  end

  test "a photo setup failure leaves all three meals saved and the other photos pending" do
    reject_breakfast_photo = lambda do |photo|
      raise ActiveRecord::RecordInvalid.new(photo) if photo.recipe.title == "Generated breakfast"
    end
    RecipePhoto.set_callback(:create, :before, reject_breakfast_photo)

    with_photo_settings(roster: @owner.id) { generate_plan }

    assert_response :ok
    generated = response.parsed_body
    plan = @owner.meal_plans.find(generated.fetch("id"))
    assert_equal 3, plan.recipes.count
    expected = { "breakfast" => "unavailable", "lunch" => "pending", "dinner" => "pending" }
    assert_equal expected, photo_statuses(generated)

    get "#{@plan_path}/#{plan.id}", headers: auth_headers(@owner)
    assert_response :ok
    assert_equal expected, photo_statuses(response.parsed_body.fetch("data"))
  ensure
    RecipePhoto.skip_callback(:create, :before, reject_breakfast_photo)
  end

  test "generation saves the day without queuing photos when the photo queue is disabled" do
    assert_no_difference "RecipePhoto.count" do
      with_photo_settings(roster: @owner.id, queue_enabled: "0") { generate_plan }
    end

    assert_response :ok
    generated = response.parsed_body
    assert_equal 3, @owner.meal_plans.find(generated.fetch("id")).recipes.count
    assert_equal({ "breakfast" => "unavailable", "lunch" => "unavailable", "dinner" => "unavailable" }, photo_statuses(generated))
  end

  test "only one plan gets photos each UTC day across accounts and old pending jobs cannot spend the new budget" do
    with_photo_settings(roster: @other_user.id) do
      Time.use_zone("Asia/Manila") do
        travel_to Time.utc(2026, 12, 12, 23, 58)
        generate_plan
        assert_response :ok
        first = @owner.meal_plans.find(response.parsed_body.fetch("id"))
        old_photos = RecipePhoto.where(recipe: first.recipes).order(:id).to_a
        assert_equal 3, old_photos.size
        assert old_photos.first.reserve_dispatch!

        assert_no_difference "RecipePhoto.count" do
          generate_plan(user: @other_user)
        end
        assert_response :ok
        second = @other_user.meal_plans.find(response.parsed_body.fetch("id"))
        assert_equal 3, second.recipes.count
        assert_equal %w[unavailable unavailable unavailable], photo_statuses(response.parsed_body).values

        travel_to Time.utc(2026, 12, 13, 0, 0)
        generate_plan(user: @other_user)
        assert_response :ok
        tomorrow = @other_user.meal_plans.find(response.parsed_body.fetch("id"))
        next_photos = RecipePhoto.where(recipe: tomorrow.recipes).order(:id).to_a
        assert_equal 3, next_photos.size
        assert_not old_photos.second.reserve_dispatch!
        assert_equal [ true, true, true ], next_photos.map(&:reserve_dispatch!)
        assert_not next_photos.first.reserve_dispatch!
        assert_equal 3, RecipePhoto::PilotBudget.find(1).attempts
      end
    end
  end

  test "a ready photo returns private bytes to its recipe owner" do
    publish_photo(recipe_snapshot: { "title" => @recipe.title, "ingredients" => [ [ "rice", "100", "g" ] ] })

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

  test "a temporary storage authentication failure leaves the saved photo available for a later request" do
    publish_photo
    outage = ->(*) { raise SupabasePhotoCredentials::Unavailable, "Simulated storage outage" }

    @stored_blob.service.stub(:open, outage) do
      get @photo_path, headers: auth_headers(@owner)
      assert_response :service_unavailable
    end

    get @photo_path, headers: auth_headers(@owner)
    assert_response :ok
    assert_equal IMAGE, response.body.b
  end

  test "a foreign linked recipe slot hides its recipe and photo while preserving the link" do
    publish_photo
    linked_plan = plan_with(@other_user, @recipe)

    get "/api/v1/users/#{@other_user.id}/meal_plans/#{linked_plan.id}", headers: auth_headers(@other_user)
    assert_response :ok
    link = linked_plan.meal_plan_recipes.sole
    slot = response.parsed_body.fetch("data").fetch("meal_plan_recipes").sole
    assert_equal({ "id" => link.id, "meal_type" => link.meal_type, "recipe" => nil, "recipe_unavailable" => true }, slot)
    assert_equal @recipe.id, link.reload.recipe_id

    get @recipe_path, headers: auth_headers(@other_user)
    assert_response :not_found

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

  test "a preparation edit hides a ready photo" do
    publish_photo
    @recipe.update!(instructions: "Toast the rice before simmering.")

    get @recipe_path, headers: auth_headers(@owner)
    assert_response :ok
    assert_equal({ "status" => "unavailable" }, response.parsed_body.dig("data", "recipe", "photo"))

    get @photo_path, headers: auth_headers(@owner)
    assert_response :not_found
  end

  private

  def square_photo(gray)
    edge = 1536
    row = "\0".b + [ gray ].pack("C") * edge
    chunks = [ [ "IHDR", [ edge, edge, 8, 0, 0, 0, 0 ].pack("N2C5") ],
      [ "IDAT", Zlib.deflate(row * edge) ], [ "IEND", "".b ] ]
    MealPhotoImageService::PNG_SIGNATURE + chunks.map do |type, data|
      [ data.bytesize ].pack("N") + type + data + [ Zlib.crc32(type + data) ].pack("N")
    end.join
  end

  def with_photo_settings(roster:, queue_enabled: "1")
    settings = { "MEAL_PHOTO_QUEUE_ENABLED" => queue_enabled, "MEAL_PHOTO_PILOT_MAX_ATTEMPTS" => "3",
      "MEAL_PHOTO_PILOT_USER_IDS" => roster.to_s }
    previous = ENV.to_hash.slice(*settings.keys)
    ENV.update(settings)
    yield
  ensure
    ENV.update(settings.keys.index_with { |key| previous[key] })
  end

  def generate_plan(user: @owner)
    meals = %w[breakfast lunch dinner].map do |meal_type|
      { "meal_type" => meal_type, "recipe" => { "title" => "Generated #{meal_type}", "steps" => [ "Cook the rice." ],
        "ingredients" => [ { "name" => "regular unenriched long-grain white rice cooked without salt", "quantity" => 100, "unit" => "g" } ] } }
    end
    provider = Minitest::Mock.new
    provider.expect(:generate_meal_plan, meals, [ String ], require_complete: true)
    OpenaiService.stub(:new, provider) do
      post "/api/v1/users/#{user.id}/meal_plans/generate", headers: auth_headers(user), as: :json
    end
    provider.verify
  end

  def photo_statuses(plan)
    plan.fetch("meal_plan_recipes").to_h { |meal| [ meal.fetch("meal_type"), meal.dig("recipe", "photo", "status") ] }
  end

  def create_user(label)
    User.new(allergy_status: "none", email: "photo-#{label}@example.test", password: "password123",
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

  def publish_photo(recipe_snapshot: nil)
    photo = RecipePhoto.create!(recipe: @recipe, recipe_snapshot: recipe_snapshot)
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
