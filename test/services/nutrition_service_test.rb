require "test_helper"
require "minitest/mock"

class NutritionServiceTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  test "every offline food has complete nutrients and usable food-specific measures" do
    foods = YAML.safe_load_file(Rails.root.join("config/recipe_ingredient_measurements.yml"))
    foods.each do |food|
      source = food.fetch("source")
      totals = food.fetch("totals")
      assert_equal NutritionService::TOTAL_KEYS.map(&:to_s).sort, totals.keys.sort, source
      assert totals.values.all? { |value| value.finite? && value >= 0 }, source
      food.fetch("names").each do |name|
        measure = RecipeIngredientMeasurement.resolve(name, food.fetch("reference_grams", 100), "g", mass_grams_per_unit: 1.0)
        assert_equal [ source, totals ], measure.values_at("source", "totals"), name
      end
      food.fetch("portions", {}).each do |unit, grams|
        measure = RecipeIngredientMeasurement.resolve(food.fetch("names").first, 1, unit, mass_grams_per_unit: nil)
        assert_equal grams, measure.fetch("grams"), "#{source} #{unit}"
      end
    end
  end

  test "incomplete production credentials skip automatic lookups" do
    Rails.env.stub(:production?, true) do
      HTTParty.stub(:post, ->(*) { flunk "Unexpected Nutritionix request" }) do
        [ [ nil, "key" ], [ "id", " " ], [ nil, nil ] ].each do |pair|
          ENV.stub(:values_at, pair) do
            assert_nil NutritionService.new.fetch_nutrition_data("apples", 100, "g")
          end
        end
      end
    end
  end

  test "missing local nutrition credentials allow offline use" do
    Rails.application.stub(:credentials, Struct.new(:nutritionix).new(nil)) do
      HTTParty.stub(:post, ->(*) { flunk "Unexpected Nutritionix request" }) do
        assert_nil NutritionService.new.fetch_nutrition_data("apples", 100, "g")
      end
    end
  end

  test "production sends the configured environment credentials without reading Rails credentials" do
    environment = { "NUTRITIONIX_APP_ID" => "production-id", "NUTRITIONIX_APP_KEY" => "production-key" }
    unexpected_credentials = -> { flunk "Production looked up encrypted Nutritionix credentials" }

    Rails.env.stub(:production?, true) do
      ENV.stub(:values_at, environment.method(:values_at)) do
        Rails.application.stub(:credentials, unexpected_credentials) do
          assert_nutritionix_lookup("production-id", "production-key")
        end
      end
    end
  end

  test "local and test lookups retain their Rails credentials" do
    credentials = Struct.new(:nutritionix).new({ app_id: "local-id", app_key: "local-key" })

    Rails.application.stub(:credentials, credentials) do
      assert_nutritionix_lookup("local-id", "local-key")
    end
  end

  private

  def assert_nutritionix_lookup(app_id, app_key)
    payload = { "foods" => [ { "serving_weight_grams" => 100 } ] }
    reply = Minitest::Mock.new
    reply.expect(:code, 200)
    reply.expect(:body, payload.to_json)
    reply.expect(:success?, true)
    reply.expect(:parsed_response, payload)

    post = ->(url, headers:, body:) do
      assert_equal "https://trackapi.nutritionix.com/v2/natural/nutrients", url
      assert_equal({ "Content-Type" => "application/json", "x-app-id" => app_id, "x-app-key" => app_key }, headers)
      assert_equal({ "query" => "100 g of apples" }, JSON.parse(body))
      reply
    end

    HTTParty.stub(:post, post) do
      assert_equal payload, NutritionService.new.fetch_nutrition_data("apples", 100, "g")
    end
    reply.verify
  end
end
