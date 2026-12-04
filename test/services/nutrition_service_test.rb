require "test_helper"
require "minitest/mock"

class NutritionServiceTest < ActiveSupport::TestCase
  self.fixture_table_names = []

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
