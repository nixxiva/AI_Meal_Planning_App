require "test_helper"
require "minitest/mock"

class MealPlanAiReplyTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []
  PLAN_RECORD_COUNTS = %w[MealPlan.count Recipe.count MealPlanRecipe.count RecipeIngredient.count Ingredient.count RecipePhoto.count].freeze
  INVALID_PLAN = "Could not validate all three meals. No plan was saved."

  setup do
    @original_env = %w[MEAL_AI_PROVIDER CLOUDFLARE_ACCOUNT_ID CLOUDFLARE_API_TOKEN MEAL_PHOTO_QUEUE_ENABLED MEAL_PLAN_GENERATION_TIMEOUT_SECONDS].to_h { |key| [ key, ENV[key] ] }
    ENV.delete("MEAL_PLAN_GENERATION_TIMEOUT_SECONDS")
    ENV["MEAL_AI_PROVIDER"] = "cloudflare"
    ENV["CLOUDFLARE_ACCOUNT_ID"] = "0123456789abcdef0123456789abcdef"
    ENV["CLOUDFLARE_API_TOKEN"] = "workers-ai-test-token"
    ENV["MEAL_PHOTO_QUEUE_ENABLED"] = "0"
    @user = User.new(allergy_status: "none", email: "meal-plan-reply@example.test", password: "password123",
      first_name: "Meal", last_name: "Planner", role: "member")
    @user.skip_confirmation!
    @user.save!
    @rice = Ingredient.create!(ingredient_name: "rice", serving_weight_grams: 100,
      calories_per_gram: 1, protein_per_gram: 0, carbs_per_gram: 1, fat_per_gram: 0)
    @user.pantry_items.create!(ingredient: @rice, name: "rice", quantity: 500, unit: "g")
    token = JWT.encode({ sub: @user.id.to_s, jti: @user.jti, scp: "user", exp: 1.hour.from_now.to_i },
      Rails.application.credentials.devise_jwt_secret_key!, "HS256")
    @headers = { "Authorization" => "Bearer #{token}" }
  end

  teardown do
    @original_env&.each { |key, value| ENV[key] = value }
  end

  test "a plan returned at the provider token limit is discarded even when its JSON is complete" do
    assert_rejected(reply(finish_reason: "length"), "Cloudflare Workers AI returned an incomplete meal plan")
  end

  test "a completed plan is saved and returned" do
    assert_difference({ "MealPlan.count" => 1, "Recipe.count" => 3, "MealPlanRecipe.count" => 3 }) do
      generate_with(reply)
      assert_response :success
    end
    saved_plan = @user.meal_plans.find(response.parsed_body.fetch("id"))
    assert_equal %w[breakfast dinner lunch], saved_plan.meal_plan_recipes.pluck(:meal_type).sort
  end

  test "a refusal is reported without saving a plan" do
    provider_reply = reply
    provider_reply.dig("choices", 0)["message"] = { "refusal" => "Unable to fulfill the request", "content" => nil }

    assert_rejected(provider_reply, "Cloudflare Workers AI declined to generate a meal plan")
  end

  test "malformed content is still rejected after the provider reports completion" do
    provider_reply = reply
    provider_reply.dig("choices", 0, "message")["content"] = "Here are your meals: ["

    assert_rejected(provider_reply, "Meal plan must contain a complete breakfast, lunch and dinner")
  end

  test "a rate limit is reported without saving or retrying" do
    assert_rejected(Faraday::TooManyRequestsError.new, "Cloudflare Workers AI rate limit exceeded")
  end

  test "a timeout is reported without saving or retrying" do
    assert_rejected(Faraday::TimeoutError.new, "Cloudflare Workers AI could not generate a response")
    assert_equal "generation_timeout", response.parsed_body["code"]
  end

  test "generation requires explicit Cloudflare configuration before client creation" do
    OpenAI::Client.stub(:new, ->(*) { flunk "Must not construct a paid client" }) do
      [ nil, "openai" ].each do |provider|
        ENV["MEAL_AI_PROVIDER"] = provider
        assert_no_difference PLAN_RECORD_COUNTS do
          post generation_path, headers: @headers, as: :json
        end
        assert_response :unprocessable_entity
        assert response.parsed_body.fetch("error").present?
      end
    end
  end

  test "ambiguous oil is corrected once with the original constraints before enrichment" do
    @user.allergies.create!(allergy_name: "Fish")
    calls = nil
    assert_difference({ "MealPlan.count" => 1, "Recipe.count" => 3, "MealPlanRecipe.count" => 3, "RecipeIngredient.count" => 3 }) do
      calls = generate_with(reply(lunch: "oil"), reply(lunch: "canola oil"))
      assert_response :success, response.body
    end
    feedback = calls.last.fetch(:messages).pluck(:content).join("\n")
    assert_includes feedback, "lunch.recipe.ingredients[0].name"
    assert_includes feedback, "Fish"
    assert_includes feedback, "500"
    assert_includes feedback, "canola oil"
    assert response.parsed_body.fetch("meal_plan_recipes").all? { |meal|
      meal.dig("recipe", "recipe_ingredients").none? { |line| line.fetch("from_pantry") }
    }
    refute Ingredient.exists?(ingredient_name: "oil")
    lunch = @user.meal_plans.sole.meal_plan_recipes.find_by!(meal_type: :lunch).recipe
    assert_equal "canola oil", lunch.ingredients.sole.ingredient_name
    assert_equal "USDA SR Legacy FDC 172336", lunch.recipe_ingredients.sole.nutrition_measure.fetch("source")
    assert_equal 500, @user.pantry_items.sole.quantity
  end

  test "the corrected day is checked again including previously valid meals and conflicting pantry food" do
    @user.allergies.create!(allergy_name: "Fish")
    sauce = Ingredient.create!(ingredient_name: "patis")
    @user.pantry_items.create!(ingredient: sauce, name: "patis", quantity: 10, unit: "g")
    assert_rejected(reply(lunch: "oil"), INVALID_PLAN, reply(lunch: "canola oil", dinner: "patis"))
  end

  test "a vegan profile rejects unknown compound foods even after correction" do
    @user.dietary_preferences.create!(pref_name: "Vegan")
    assert_rejected(reply(lunch: "house broth"), INVALID_PLAN, reply(lunch: "house broth"))
  end

  test "missing USDA coverage alone does not trigger correction" do
    Rails.application.credentials.stub(:nutritionix, { app_id: "test", app_key: "test" }) do
      generate_with(reply(lunch: "calamansi juice"))
    end
    assert_response :success, response.body
    lunch = @user.meal_plans.sole.meal_plan_recipes.find_by!(meal_type: :lunch).recipe
    assert_nil lunch.recipe_ingredients.sole.nutrition_measure
    assert_equal false, NutritionService.new.recipe_nutrition(lunch).fetch(:nutrition_available)
  end

  test "a restriction in the cooking steps invalidates an otherwise valid day" do
    @user.allergies.create!(allergy_name: "Fish")
    candidate = reply
    message = candidate.dig("choices", 0, "message")
    message["content"] = message["content"].sub("Cook", "Season with patis.")
    assert_rejected(candidate, INVALID_PLAN, candidate)
  end

  test "legacy none diet alone permits generation" do
    @user.dietary_preferences.insert_all!([ { pref_name: " NoNe " } ])
    assert_difference("MealPlan.count", 1) { generate_with(reply) }
    assert_response :success
  end

  test "unsupported legacy profiles stop before calling the provider and identify the field on recovery" do
    @user.allergies.insert_all!([ { allergy_name: "private additive" } ])
    @user.update_column(:allergy_status, "listed")
    @user.dietary_preferences.insert_all!([ { pref_name: "none" } ])
    headers = @headers.merge("Idempotency-Key" => SecureRandom.uuid)
    assert_no_difference(PLAN_RECORD_COUNTS) do
      OpenaiService.stub(:new, ->(*) { flunk "Unsupported profile reached provider" }) do
        post generation_path, headers: headers, as: :json
      end
    end
    assert_response :unprocessable_entity
    refute_includes response.body, "private additive"
    assert_equal "unsupported_food_profile", response.parsed_body.fetch("code")
    assert_match(/allerg/i, response.parsed_body.fetch("error"))
    rejected = response.parsed_body
    get generation_path.sub(/generate\z/, "generation_status"), headers: headers, as: :json
    assert_response :unprocessable_entity
    assert_equal rejected, response.parsed_body
  end

  test "an overflowing quantity and empty ingredients fail before any write" do
    [ [], [ { name: "water", quantity: 10**310, unit: "g" } ] ].each do |items|
      candidate = reply
      message = candidate.dig("choices", 0, "message")
      day = JSON.parse(message["content"])
      day.last["recipe"]["ingredients"] = items
      message["content"] = day.to_json
      assert_rejected(candidate, INVALID_PLAN, candidate)
    end
  end

  test "an empty provider answer is not a correctable recipe" do
    candidate = reply
    candidate.dig("choices", 0, "message")["content"] = " "
    assert_rejected(candidate, "Cloudflare Workers AI returned empty response")
  end

  test "a correction timeout shares the initial deadline and leaves no plan" do
    budgets = []
    original = Timeout.method(:timeout)
    observe = lambda do |seconds, error_class = nil, *args, &work|
      budgets << seconds if error_class == OpenaiService::ProviderTimeout
      original.call(seconds, error_class, *args, &work)
    end
    Timeout.stub(:timeout, observe) do
      assert_rejected(reply(lunch: "oil"), "Cloudflare Workers AI could not generate a response", Faraday::TimeoutError.new)
    end
    assert_equal [ 45 ], budgets
  end

  test "provider failure during correction does not cause a third call" do
    assert_rejected(reply(lunch: "oil"), "Cloudflare Workers AI rate limit exceeded", Faraday::TooManyRequestsError.new)
    assert_equal "generation_provider_error", response.parsed_body["code"]
  end

  test "the opt-in 60 second experiment can receive a correction after the default deadline" do
    ENV["MEAL_PLAN_GENERATION_TIMEOUT_SECONDS"] = "60"
    with_simulated_deadline(60) do
      generate_with(reply(lunch: "oil"), reply)
    end
    assert_response :success
    assert_equal 3, @user.meal_plans.sole.meal_plan_recipes.count
  end

  test "the same 52 second correction expires with the default deadline" do
    with_simulated_deadline(45) do
      assert_rejected(reply(lunch: "oil"), "Cloudflare Workers AI could not generate a response", reply)
    end
    assert_equal "generation_timeout", response.parsed_body["code"]
  end

  test "a correction outside the experimental deadline leaves no records" do
    ENV["MEAL_PLAN_GENERATION_TIMEOUT_SECONDS"] = "60"
    with_simulated_deadline(60, correction_at: 61) do
      assert_rejected(reply(lunch: "oil"), "Cloudflare Workers AI could not generate a response", reply)
    end
    assert_equal "generation_timeout", response.parsed_body["code"]
  end

  private

  def with_simulated_deadline(expected, correction_at: 52)
    @correction_arrival = correction_at
    original = Timeout.method(:timeout)
    simulate = lambda do |seconds, error_class = nil, *args, &work|
      if error_class == OpenaiService::ProviderTimeout
        assert_equal expected, seconds
        assert_equal expected, @transport_deadline
        @test_deadline = seconds
        work.call(*args)
      else
        original.call(seconds, error_class, *args, &work)
      end
    end
    Timeout.stub(:timeout, simulate) { yield }
  end

  def generation_path
    "/api/v1/users/#{@user.id}/meal_plans/generate"
  end

  def assert_rejected(provider_reply, error, *corrections)
    assert_no_difference PLAN_RECORD_COUNTS do
      NutritionService.stub(:new, ->(*) { flunk "Rejected candidates must not reach enrichment" }) do
        generate_with(provider_reply, *corrections)
      end
    end
    assert_response :unprocessable_entity
    assert_equal error, response.parsed_body.fetch("error")
  end

  def generate_with(*replies)
    calls = []
    deadline = -> { @test_deadline }
    arrival = @correction_arrival
    client = Object.new
    client.define_singleton_method(:chat) do |parameters:|
      calls << parameters
      if calls.size == 2 && arrival && arrival >= deadline.call
        raise OpenaiService::ProviderTimeout, "Cloudflare Workers AI could not generate a response"
      end
      provider_reply = replies.fetch(calls.size - 1)
      raise provider_reply if provider_reply.is_a?(Exception)

      provider_reply
    end
    open_client = lambda do |**options|
      @transport_deadline = options.fetch(:request_timeout)
      client
    end
    OpenAI::Client.stub(:new, open_client) do
      HTTParty.stub(:post, ->(*) { flunk "Unexpected nutrition request" }) do
        post generation_path, headers: @headers, as: :json
      end
    end
    assert_equal replies.size, calls.size
    calls.each do |call|
      assert_equal OpenaiService::CLOUDFLARE_MODEL, call.fetch(:model)
      assert_equal 2500, call.fetch(:max_tokens)
      assert_equal "json_schema", call.dig(:response_format, :type)
    end
    calls
  end

  def reply(finish_reason: "stop", **foods)
    meals = %w[breakfast lunch dinner].map do |type|
      { meal_type: type, recipe: { title: "#{type} bowl", steps: [ "Cook" ],
        ingredients: [ { name: foods.fetch(type.to_sym, "cooked white rice"), quantity: 50, unit: "g" } ] } }
    end
    { "choices" => [ { "finish_reason" => finish_reason, "message" => { "content" => meals.to_json } } ] }
  end
end
