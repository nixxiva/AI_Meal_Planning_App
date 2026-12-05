class CloudflareWorkersAi
  class ConfigurationError < StandardError; end

  def self.selected?
    case ENV.fetch("MEAL_AI_PROVIDER", "openai")
    when "cloudflare" then true
    when "openai" then false
    else
      raise ConfigurationError, "MEAL_AI_PROVIDER must be openai or cloudflare"
    end
  end

  def initialize
    @account_id = ENV["CLOUDFLARE_ACCOUNT_ID"].to_s.strip
    unless @account_id.match?(/\A[0-9a-f]{32}\z/i)
      raise ConfigurationError, "Cloudflare Workers AI needs a valid account ID"
    end
  end

  def api_base_url
    "https://api.cloudflare.com/client/v4/accounts/#{@account_id}/ai"
  end

  def api_token
    token = ENV["CLOUDFLARE_API_TOKEN"].to_s.strip
    unless token.match?(/\A[!-~]+\z/)
      raise ConfigurationError, "Cloudflare Workers AI needs a valid API token"
    end

    token
  end
end
