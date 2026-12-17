class OpenaiService
  class ProviderError < RuntimeError; end
  class ProviderTimeout < ProviderError; end

  CLOUDFLARE_MODEL = "@cf/meta/llama-3.3-70b-instruct-fp8-fast"
  OPENAI_MODEL = "gpt-4o-mini"
  MEAL_PLAN_SCHEMA = {
    type: "array",
    minItems: 3,
    maxItems: 3,
    items: {
      type: "object",
      properties: {
        meal_type: { type: "string", enum: %w[breakfast lunch dinner] },
        recipe: {
          type: "object",
          properties: {
            title: { type: "string" },
            steps: { type: "array", minItems: 1, items: { type: "string" } },
            ingredients: {
              type: "array",
              items: {
                type: "object",
                properties: {
                  name: { type: "string" },
                  quantity: { type: "number" },
                  unit: { type: "string" }
                },
                required: %w[name quantity unit]
              }
            }
          },
          required: %w[title steps ingredients]
        }
      },
      required: %w[meal_type recipe]
    }
  }.freeze

  def initialize(free_only: false, request_timeout: 45)
    @cloudflare = CloudflareWorkersAi.selected?
    if free_only && !@cloudflare
      raise CloudflareWorkersAi::ConfigurationError, "Meal plan generation requires Cloudflare Workers AI"
    end
    if @cloudflare
      config = CloudflareWorkersAi.new
      @client = OpenAI::Client.new(
        access_token: config.api_token, uri_base: config.api_base_url, api_type: :openai,
        api_version: "v1", request_timeout: request_timeout, log_errors: false
      )
    else
      @client = OpenAI::Client.new(access_token: ENV["OPENAI_API_KEY"])
    end
  end

  def generate_meal_plan(prompt, require_complete: false)
    parameters = {
      model: @cloudflare ? CLOUDFLARE_MODEL : OPENAI_MODEL,
      messages: [
        { role: "system", content: "You are a helpful nutritionist." },
        { role: "user", content: prompt }
      ]
    }
    # The model's default token limit is too low for a full day of recipes.
    parameters.merge!(max_tokens: 2500, temperature: 0.2) if @cloudflare
    if @cloudflare && require_complete
      parameters[:response_format] = { type: "json_schema", json_schema: MEAL_PLAN_SCHEMA }
    end
    response = @client.chat(parameters: parameters)

    choices = response["choices"] if response.is_a?(Hash)
    choice = choices.first if choices.is_a?(Array)
    choice = {} unless choice.is_a?(Hash)
    message = choice["message"]
    message = {} unless message.is_a?(Hash)
    if require_complete
      raise ProviderError, "#{provider_name} declined to generate a meal plan" if message["refusal"].present?
      raise ProviderError, "#{provider_name} returned an incomplete meal plan" unless choice["finish_reason"] == "stop"
    end

    content = message["content"]
    raise ProviderError, "#{provider_name} returned empty response" unless content.is_a?(String)

    cleaned = content.gsub(/```json|```/i, "").strip
    raise ProviderError, "#{provider_name} returned empty response" if require_complete && cleaned.empty?

    cleaned.empty? ? "[]" : cleaned
  rescue Faraday::TooManyRequestsError
    raise ProviderError, "#{provider_name} rate limit exceeded"
  rescue Faraday::TimeoutError
    raise unless @cloudflare

    raise ProviderTimeout, "Cloudflare Workers AI could not generate a response"
  rescue Faraday::Error
    raise unless @cloudflare

    raise ProviderError, "Cloudflare Workers AI could not generate a response"
  end

  private

  def provider_name
    @cloudflare ? "Cloudflare Workers AI" : "OpenAI"
  end
end
