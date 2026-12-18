require "test_helper"
require "minitest/mock"

class MealPlanGenerationRecoveryTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  setup do
    @owner = confirmed_member("generation-recovery@example.test")
    @key = SecureRandom.uuid
    @calls = 0
  end

  test "retry after a lost response recovers the committed plan and avoids another provider call" do
    with_provider do
      assert_difference "MealPlan.count", 1 do
        disconnected = ->(*) { raise IOError, "Connection lost while rendering saved plan" }
        MealPlanPantryEstimate.stub(:new, disconnected) do
          generate
        end
        assert_operator response.status, :>=, 400
      end
      saved_id = @owner.meal_plans.sole.id
      later_plan = @owner.meal_plans.create!(start_date: Date.current, end_date: Date.current)
      assert_operator later_plan.id, :>, saved_id
      generation = MealPlanGeneration.find_by!(user: @owner, request_key: @key)
      recorded = generation.attributes

      assert_no_difference [ "MealPlanGeneration.count", "MealPlan.count", "Recipe.count", "MealPlanRecipe.count" ] do
        generation_status(key: @key.upcase)
        assert_response :ok
        assert_includes response.headers["Cache-Control"], "no-store"
        assert_equal saved_id, response.parsed_body.fetch("id")
        assert_equal 3, response.parsed_body.fetch("meal_plan_recipes").size
      end
      assert_equal recorded, generation.reload.attributes
      assert_equal 1, @calls

      assert_no_difference [ "MealPlan.count", "Recipe.count", "MealPlanRecipe.count" ] do
        generate
        assert_response :ok
      end
      assert_equal saved_id, response.parsed_body.fetch("id")
      assert_equal 3, response.parsed_body.fetch("meal_plan_recipes").size
      assert_equal 1, @calls
    end
  end

  test "an overlapping request with the same key cannot start its own generation" do
    overlapping = open_session
    overlap = lambda do
      return unless @calls == 1

      generation_status(session: overlapping)
      assert_equal 409, overlapping.response.status
      assert_equal "generation_in_progress", overlapping.response.parsed_body.fetch("code")
      generate(session: overlapping)
    end

    with_provider(before_reply: overlap) do
      assert_difference "MealPlan.count", 1 do
        generate
      end
      assert_response :ok
    end
    assert_equal 409, overlapping.response.status
    assert_equal "generation_in_progress", overlapping.response.parsed_body.fetch("code")
    assert_equal 1, @calls
  end

  test "a key cannot be reused with different maintenance consent" do
    with_provider do
      generate
      assert_response :ok

      assert_no_difference "MealPlan.count" do
        generate(params: { full_day_maintenance: true })
        assert_response :conflict
      end
      assert_equal "idempotency_conflict", response.parsed_body.fetch("code")
      assert_equal 1, @calls
    end
  end

  test "key state belongs to the authenticated owner and a different key starts a new plan" do
    other = confirmed_member("other-generation-recovery@example.test")

    with_provider do
      generate
      assert_response :ok
      first_id = response.parsed_body.fetch("id")

      generate(owner: other)
      assert_response :ok
      assert_equal other.id, other.meal_plans.find(response.parsed_body.fetch("id")).user_id

      generate(key: SecureRandom.uuid)
      assert_response :ok
      refute_equal first_id, response.parsed_body.fetch("id")
      assert_equal 2, @owner.meal_plans.count
      assert_equal 3, @calls
    end
  end

  test "a known rejection is replayed without a second pair of provider calls" do
    with_provider(reply: []) do
      assert_no_difference "MealPlan.count" do
        generate
        assert_response :unprocessable_entity
        original_error = response.parsed_body

        generate
        assert_response :unprocessable_entity
        assert_equal original_error, response.parsed_body
      end
      assert_equal 2, @calls
    end
  end

  test "generation status rejects invalid keys and does not reveal another owner's plan" do
    other = confirmed_member("other-status@example.test")

    with_provider do
      generate
      assert_response :ok

      assert_no_difference [ "MealPlanGeneration.count", "MealPlan.count" ] do
        generation_status(owner: other)
        assert_response :not_found
        assert_equal "generation_not_found", response.parsed_body.fetch("code")

        generation_status(key: SecureRandom.uuid)
        assert_response :not_found
        assert_equal "generation_not_found", response.parsed_body.fetch("code")

        generation_status(key: "invalid")
        assert_response :unprocessable_entity
        assert_equal "invalid_idempotency_key", response.parsed_body.fetch("code")
      end
      assert_equal 1, @calls
    end
  end

  test "a provider timeout leaves an uncertain action that is not sent again" do
    with_provider(before_reply: -> { raise OpenaiService::ProviderTimeout, "Provider response timed out" }) do
      assert_no_difference "MealPlan.count" do
        generate
        assert_operator response.status, :>=, 400

        generate
        assert_response :conflict
        assert_equal "generation_uncertain", response.parsed_body.fetch("code")
      end
      assert_equal 1, @calls
    end
  end

  test "deleting a saved plan does not let the same action generate again" do
    with_provider do
      generate
      assert_response :ok
      @owner.meal_plans.sole.destroy!

      assert_no_difference "MealPlan.count" do
        generate
        assert_response 410
        assert_equal "generation_plan_deleted", response.parsed_body.fetch("code")
      end
      assert_equal 1, @calls
    end
  end

  test "an expired unfinished action is uncertain and never calls the provider again" do
    MealPlanGeneration.create!(user: @owner, request_key: @key, full_day_maintenance: false,
      created_at: (MealPlanGeneration::UNCERTAIN_AFTER + 1.minute).ago)

    with_provider do
      assert_no_difference "MealPlan.count" do
        generate
        assert_response :conflict
        assert_equal "generation_uncertain", response.parsed_body.fetch("code")
      end
      assert_equal 0, @calls
    end
  end

  test "the database refuses two claims for the same owner and request key" do
    claim = { user_id: @owner.id, request_key: @key, full_day_maintenance: false }
    MealPlanGeneration.insert_all!([ claim ])

    assert_raises ActiveRecord::RecordNotUnique do
      MealPlanGeneration.transaction(requires_new: true) do
        MealPlanGeneration.insert_all!([ claim ])
      end
    end
    assert_equal 1, MealPlanGeneration.where(user: @owner, request_key: @key).count
  end

  test "an invalid key cannot create a plan or reach the provider" do
    with_provider do
      assert_no_difference "MealPlan.count" do
        generate(key: "invalid")
        assert_response :unprocessable_entity
      end
      assert_equal 0, @calls
    end
  end

  private

  def confirmed_member(email)
    user = User.new(allergy_status: "none", email: email, password: "password123",
      first_name: "Meal", last_name: "Planner", role: "member")
    user.skip_confirmation!
    user.save!
    user
  end

  def generate(owner: @owner, key: @key, params: {}, session: self)
    session.post "/api/v1/users/#{owner.id}/meal_plans/generate",
      headers: generation_headers(owner, key),
      params: params, as: :json
  end

  def generation_status(owner: @owner, key: @key, session: self)
    session.get "/api/v1/users/#{owner.id}/meal_plans/generation_status", headers: generation_headers(owner, key), as: :json
  end

  def generation_headers(owner, key)
    token = JWT.encode({ sub: owner.id.to_s, jti: owner.jti, scp: "user", exp: 1.hour.from_now.to_i },
      Rails.application.credentials.devise_jwt_secret_key!, "HS256")
    { "Authorization" => "Bearer #{token}", "Idempotency-Key" => key }
  end

  def with_provider(reply: valid_meals, before_reply: nil)
    request = lambda do
      @calls += 1
      before_reply&.call
      reply
    end
    client = Object.new
    client.define_singleton_method(:generate_meal_plan) { |*, **| request.call }

    OpenaiService.stub(:new, client) do
      HTTParty.stub(:post, ->(*) { flunk "Unexpected nutrition request" }) do
        RecipePhoto.stub(:enabled?, false) { yield }
      end
    end
  end

  def valid_meals
    %w[breakfast lunch dinner].map do |slot|
      { "meal_type" => slot, "recipe" => { "title" => "#{slot} bowl", "steps" => [ "Serve the cooked rice." ],
        "ingredients" => [ { "name" => "cooked white rice", "quantity" => 50, "unit" => "g" } ] } }
    end
  end
end
