require "test_helper"
require "minitest/mock"

class RecipeSwapSuggestionTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  setup do
    @owner = create_member("owner")
    @other_member = create_member("other")
    @ingredient = Ingredient.create!(ingredient_name: "eggs")
    @recipe = @owner.recipes.create!(title: "Egg salad", instructions: "Cook the eggs.")
    @row = @recipe.recipe_ingredients.create!(ingredient: @ingredient, quantity: 1, unit: "egg")
    @other_recipe = @owner.recipes.create!(title: "Omelet", instructions: "Whisk the eggs.")
    @other_row = @other_recipe.recipe_ingredients.create!(ingredient: @ingredient, quantity: 2, unit: "eggs")
  end

  test "suggests a swap using current restrictions for one ingredient without editing the recipe" do
    saved_headers = auth_headers(@owner)
    @owner.allergies.create!(allergy_name: "Peanuts")
    @owner.disliked_ingredients.create!(ingredient_name: "Celery")
    @owner.dietary_preferences.create!(pref_name: "Vegetarian")

    assert_no_changes -> { @row.reload.attributes } do
      with_provider_reply("Tofu") do |prompts|
        post swap_path, headers: saved_headers, as: :json
        assert_response :ok
        assert_equal({ "status" => "suggested", "suggestion" => "Tofu" }, response.parsed_body)
        assert_includes prompts.sole, "eggs"
        assert_includes prompts.sole, "Peanuts"
        assert_includes prompts.sole, "Celery"
        assert_includes prompts.sole, "Vegetarian"
      end
    end
  end

  test "requires a session and scopes recipe and ingredient before requesting a swap" do
    OpenaiService.stub(:new, ->(*) { flunk "An invalid request must not reach the provider" }) do
      post swap_path, as: :json
      assert_response :unauthorized

      post swap_path, headers: auth_headers(@other_member), as: :json
      assert_response :not_found

      post swap_path(@other_row), headers: auth_headers(@owner), as: :json
      assert_response :not_found
    end
  end

  test "returns no suggestion when there is no result or an exact excluded match" do
    @owner.allergies.create!(allergy_name: "Tofu")
    [ "", "[]", "  TOFU  " ].each do |value|
      with_provider_reply(value) do |prompts|
        post swap_path, headers: auth_headers(@owner), as: :json
        assert_response :ok
        assert_equal({ "status" => "no_suggestion" }, response.parsed_body)
        assert_equal 1, prompts.size
      end
    end
  end

  test "a fish allergy rules out patis and unverified sauces without a correction" do
    @owner.allergies.create!(allergy_name: "Fish")
    [ "patis", "house sauce" ].each do |food|
      with_provider_reply(food) do |prompts|
        post swap_path, headers: auth_headers(@owner), as: :json
        assert_response :ok
        assert_equal "no_suggestion", response.parsed_body.fetch("status")
        assert_equal 1, prompts.size
      end
    end
  end

  test "separates a timeout and provider failure from no suggestion without retrying" do
    {
      Faraday::TimeoutError.new("private upstream details") => 504,
      OpenaiService::ProviderTimeout.new("private upstream details") => 504,
      RuntimeError.new("private upstream details") => 502
    }.each do |error, http_status|
      with_provider_reply(error) do |prompts|
        post swap_path, headers: auth_headers(@owner), as: :json
        assert_response http_status
        expected_status = http_status == 504 ? "timeout" : "error"
        assert_equal expected_status, response.parsed_body.fetch("status")
        assert_not_includes response.body, "private upstream details"
        assert_equal 1, prompts.size
      end
    end
  end

  test "rejects malformed provider content instead of showing it as a swap" do
    with_provider_reply("Tofu\nPrivate upstream details") do
      post swap_path, headers: auth_headers(@owner), as: :json
      assert_response :bad_gateway
      assert_equal "error", response.parsed_body.fetch("status")
      assert_not_includes response.body, "Private upstream details"
    end
  end

  test "the swap deadline interrupts a provider that does not return" do
    calls = 0
    provider = Object.new
    provider.define_singleton_method(:generate_meal_plan) do |*|
      calls += 1
      sleep 5
      raise "The swap deadline should interrupt this request"
    end
    with_timeout = Timeout.method(:timeout)
    shorten_deadline = lambda do |seconds, error_class = nil, *arguments, &work|
      if error_class == RecipeSuggestionService::TimedOut
        assert_equal 50, seconds
        seconds = 0.1
      end
      with_timeout.call(seconds, error_class, *arguments, &work)
    end

    OpenaiService.stub(:new, provider) do
      Timeout.stub(:timeout, shorten_deadline) do
        post swap_path, headers: auth_headers(@owner), as: :json
      end
    end

    assert_response 504
    assert_equal "timeout", response.parsed_body.fetch("status")
    assert_equal 1, calls
  end

  private

  def with_provider_reply(value)
    prompts = []
    provider = Object.new
    provider.define_singleton_method(:generate_meal_plan) do |prompt|
      prompts << prompt
      raise value if value.is_a?(Exception)

      value
    end
    OpenaiService.stub(:new, provider) { yield prompts }
  end

  def swap_path(row = @row)
    "/api/v1/recipes/#{@recipe.id}/ingredients/#{row.id}/swap_suggestion"
  end

  def create_member(label)
    User.new(allergy_status: "none", email: "swap-#{label}@example.test", password: "password123",
      first_name: "Meal", last_name: label, role: "member").tap do |user|
      user.skip_confirmation!
      user.save!
    end
  end

  def auth_headers(user)
    token = JWT.encode({ sub: user.id.to_s, jti: user.jti, scp: "api_v1_user", exp: 1.hour.from_now.to_i },
      Rails.application.credentials.devise_jwt_secret_key!, "HS256")
    { "Authorization" => "Bearer #{token}" }
  end
end
