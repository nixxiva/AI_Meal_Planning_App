require "test_helper"
require "minitest/mock"

class FoodPreferencesTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  setup do
    @member = member("owner")
    @base = "/api/v1/users/#{@member.id}"
    @profile = "#{@base}/user_profile"
    @headers = auth_headers(@member)
  end

  test "food choices require authentication and expose every supported name in the right category" do
    path = "/api/v1/food_preferences/options"
    get path, as: :json
    assert_response :unauthorized
    get path, headers: auth_headers(member("pending", confirmed: false)), as: :json
    assert_response :unauthorized
    get path, headers: @headers, as: :json
    assert_response :ok
    options = response.parsed_body
    assert_equal %w[allergies dietary_restrictions preferences], options.keys.sort
    options.each do |category, entries|
      assert_equal entries.size, entries.pluck("value").uniq.size
      entries.each do |entry|
        assert_predicate entry.fetch("label"), :present?
        assert_kind_of String, entry.fetch("description")
        assert_kind_of Array, entry.fetch("aliases")
        rules = category == "allergies" ? MealFoodPolicy::ALLERGIES : MealFoodPolicy::DIETS
        entry.fetch("aliases").each do |name|
          assert_equal rules.fetch(entry.fetch("value")), rules.fetch(name)
        end
      end
      names = entries.flat_map { |item| [ item.fetch("value"), *item.fetch("aliases") ] }
      expected = case category
      when "allergies" then MealFoodPolicy::ALLERGIES.keys
      when "dietary_restrictions" then MealFoodPolicy::DIETS.select { |_, groups| groups.any? }.keys
      when "preferences" then MealFoodPolicy::DIETS.select { |_, groups| groups.empty? }.keys
      end
      assert_equal expected.sort, names.sort
    end
  end

  test "old clients cannot clear a review by editing rows or resubmitting a stale answer" do
    change(allergy_status: "none")
    change(allergies_attributes: [ { allergy_name: "Fish" } ])
    assert_status "listed"
    change(allergy_status: "needs_review")
    change(allergy_status: "needs_review")
    assert_response :ok
    change(allergies_attributes: [ { id: @member.allergies.reload.sole.id, _destroy: true } ])
    assert_response :ok
    assert_status "needs_review"
    change(allergy_status: "none", resolve_allergy_review: "false")
    assert_response :unprocessable_entity
    assert_status "needs_review"
  end

  test "explicit choices are validated against final rows and refused atomically" do
    assert_status "unanswered"
    change(allergy_status: "listed")
    assert_response :unprocessable_entity
    assert_equal "allergy_review_required", response.parsed_body.fetch("code")
    change(allergy_status: "none", allergies_attributes: [ { allergy_name: "Milk" } ])
    assert_response :unprocessable_entity
    assert_empty @member.allergies.reload
    change(allergy_status: "listed", allergies_attributes: [ { allergy_name: "Peanuts" } ])
    assert_response :ok
    assert_status "listed"
    allergy = @member.allergies.reload.sole
    change(allergy_status: "none")
    assert_response :unprocessable_entity
    assert_equal "Peanuts", allergy.reload.allergy_name
    change(allergy_status: "none", allergies_attributes: [ { id: allergy.id, _destroy: true } ])
    assert_response :ok
    assert_empty @member.allergies.reload
    assert_status "none"
  end

  test "unlisted allergy survives skip unrelated edits and rejected updates without storing new names" do
    change(allergy_status: "listed", allergies_attributes: [ { allergy_name: "Eggs" } ])
    assert_response :ok
    change(allergy_status: "needs_review")
    assert_response :ok
    change(onboarding_finished: true)
    assert_response :ok
    change(first_name: "Changed")
    assert_response :ok
    change(allergy_status: "listed", resolve_allergy_review: true, allergies_attributes: [ { allergy_name: "private additive" } ])
    assert_response :unprocessable_entity
    refute_includes response.body, "private additive"
    assert_equal [ "Eggs" ], @member.allergies.reload.pluck(:allergy_name)
    assert_status "needs_review"
    change(allergy_status: "listed")
    assert_response :unprocessable_entity
    assert_status "needs_review"
    change(allergy_status: "listed", resolve_allergy_review: true)
    assert_response :ok
    assert_status "listed"
  end

  test "a stale no-allergy submission cannot clear an unlisted allergy" do
    change(allergy_status: "needs_review")
    assert_response :ok
    change(allergy_status: "none", first_name: "Overwrite")
    assert_response :unprocessable_entity
    assert_status "needs_review"
    assert_equal "owner", @member.first_name
    change(allergy_status: "none", resolve_allergy_review: true)
    assert_response :ok
    assert_status "none"
  end

  test "standalone allergy routes cannot implicitly declare no allergies or clear a review flag" do
    change(allergy_status: "none")
    assert_response :ok
    post "#{@base}/allergies", params: { allergy: { allergy_name: "Milk" } }, headers: @headers, as: :json
    assert_response :created
    id = response.parsed_body.fetch("id")
    assert_status "listed"
    delete "#{@base}/allergies/#{id}", headers: @headers, as: :json
    assert_response :no_content
    assert_status "unanswered"
    change(allergy_status: "needs_review")
    assert_response :ok
    post "#{@base}/allergies", params: { allergy: { allergy_name: "Soy" } }, headers: @headers, as: :json
    assert_response :created
    assert_status "needs_review"
  end

  test "another account cannot set allergy status" do
    patch @profile, params: { user: { allergy_status: "none" } }, headers: auth_headers(member("other")), as: :json
    assert_response :forbidden
    assert_status "unanswered"
  end

  test "unanswered and unlisted block recommendations but allow reading saved plans" do
    recipe = @member.recipes.create!(title: "Eggs", instructions: "Cook eggs.")
    row = recipe.recipe_ingredients.create!(ingredient: Ingredient.create!(ingredient_name: "eggs"), quantity: 1, unit: "egg")
    [ "unanswered", "needs_review" ].each do |status|
      change(allergy_status: status) if status == "needs_review"
      assert_status status
      OpenaiService.stub(:new, ->(*) { flunk "Unreviewed profile reached the provider" }) do
        assert_no_difference %w[MealPlan.count Recipe.count Ingredient.count RecipeIngredient.count RecipePhoto.count] do
          [ "#{@base}/meal_plans/generate", "/api/v1/recipes/#{recipe.id}/adjust",
            "/api/v1/recipes/#{recipe.id}/ingredients/#{row.id}/swap_suggestion" ].each do |path|
            post path, params: path.end_with?("/adjust") ? { target_calories: 400 } : {}, headers: @headers, as: :json
            assert_response :unprocessable_entity
            assert_equal "allergy_review_required", response.parsed_body.fetch("code")
          end
        end
      end
      get "#{@base}/meal_plans", headers: @headers, as: :json
      assert_response :ok
    end
  end

  private

  def member(label, confirmed: true)
    User.new(email: "options-#{label}@example.test", password: "password123",
      first_name: label, last_name: "Test", role: "member").tap do |user|
      user.skip_confirmation! if confirmed
      user.save!
    end
  end

  def auth_headers(user)
    token = JWT.encode({ sub: user.id.to_s, jti: user.jti, scp: "user", exp: 1.hour.from_now.to_i },
      Rails.application.credentials.devise_jwt_secret_key!, "HS256")
    { "Authorization" => "Bearer #{token}" }
  end

  def change(attributes)
    patch @profile, params: { user: attributes }, headers: @headers, as: :json
  end

  def assert_status(expected)
    get @profile, headers: @headers, as: :json
    assert_response :ok
    assert_equal expected, response.parsed_body.fetch("allergy_status")
    assert_equal expected, @member.reload.allergy_status
  end
end
