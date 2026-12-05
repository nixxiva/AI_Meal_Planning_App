require "test_helper"
require "minitest/mock"

class OpenaiServiceCloudflareTest < ActiveSupport::TestCase
  self.fixture_table_names = []
  ACCOUNT_ID = "0123456789abcdef0123456789abcdef"
  TOKEN = "workers-ai-test-token"
  CONFIG_KEYS = %w[MEAL_AI_PROVIDER CLOUDFLARE_ACCOUNT_ID CLOUDFLARE_API_TOKEN].freeze
  CHAT_PATH = "/client/v4/accounts/#{ACCOUNT_ID}/ai/v1/chat/completions"

  setup do
    @original_environment = CONFIG_KEYS.to_h { |key| [ key, ENV[key] ] }
    ENV["MEAL_AI_PROVIDER"] = "cloudflare"
    ENV["CLOUDFLARE_ACCOUNT_ID"] = ACCOUNT_ID
    ENV["CLOUDFLARE_API_TOKEN"] = TOKEN
  end

  teardown do
    @original_environment&.each { |key, value| ENV[key] = value }
  end

  test "sends the meal plan request to the Cloudflare chat endpoint" do
    requests = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.post(CHAT_PATH) do |request|
        assert_equal "api.cloudflare.com", request.url.host
        assert_equal "https", request.url.scheme
        assert_equal "Bearer #{TOKEN}", request.request_headers.fetch("Authorization")
        payload = JSON.parse(request.body)
        assert_equal "@cf/meta/llama-3.3-70b-instruct-fp8-fast", payload.fetch("model")
        assert_operator payload.fetch("max_tokens"), :>, 256
        assert_equal "json_schema", payload.dig("response_format", "type")
        assert_equal 3, payload.dig("response_format", "json_schema", "minItems")
        assert_equal 3, payload.dig("response_format", "json_schema", "maxItems")
        recipe_schema = payload.dig("response_format", "json_schema", "items", "properties", "recipe")
        assert_includes recipe_schema.fetch("required"), "steps"
        assert_equal({ "type" => "array", "minItems" => 1, "items" => { "type" => "string" } }, recipe_schema.dig("properties", "steps"))
        assert_not recipe_schema.fetch("properties").key?("instructions")
        assert_equal "Make breakfast, lunch and dinner.", payload.fetch("messages").last.fetch("content")
        provider_reply([ { meal_type: "breakfast" } ].to_json)
      end
    end

    with_stubbed_requests(requests) do
      content = OpenaiService.new.generate_meal_plan("Make breakfast, lunch and dinner.", require_complete: true)

      assert_equal [ { "meal_type" => "breakfast" } ], JSON.parse(content)
    end
  end

  test "rejects an incomplete plan returned by Cloudflare" do
    requests = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.post(CHAT_PATH) { provider_reply("[]", finish_reason: "length") }
    end

    with_stubbed_requests(requests) do
      error = assert_raises(RuntimeError) do
        OpenaiService.new.generate_meal_plan("Make a plan.", require_complete: true)
      end

      assert_equal "Cloudflare Workers AI returned an incomplete meal plan", error.message
    end
  end

  test "a Cloudflare error surfaces a safe message without a fallback request" do
    requests = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.post(CHAT_PATH) do |request|
        assert_not JSON.parse(request.body).key?("response_format")
        [ 403, { "Content-Type" => "application/json" }, { errors: [ { message: "Unexpected #{TOKEN}" } ] }.to_json ]
      end
    end

    with_stubbed_requests(requests) do
      error = assert_raises(RuntimeError) do
        OpenaiService.new.generate_meal_plan("Make a plan.")
      end

      assert_equal "Cloudflare Workers AI could not generate a response", error.message
    end
  end

  test "an absent Cloudflare token fails before building an API client" do
    ENV.delete("CLOUDFLARE_API_TOKEN")

    OpenAI::Client.stub(:new, ->(*) { flunk "No client should be initialized" }) do
      error = assert_raises(CloudflareWorkersAi::ConfigurationError) { OpenaiService.new }
      assert_equal "Cloudflare Workers AI needs a valid API token", error.message
    end
  end

  private

  def with_stubbed_requests(requests)
    build = OpenAI::Client.method(:new)
    constructor = lambda do |options|
      build.call(options) { |connection| connection.adapter(:test, requests) }
    end
    OpenAI::Client.stub(:new, constructor) { yield }
    requests.verify_stubbed_calls
  end

  def provider_reply(content, finish_reason: "stop")
    body = { choices: [ { finish_reason: finish_reason, message: { content: content } } ] }
    [ 200, { "Content-Type" => "application/json" }, body.to_json ]
  end
end
