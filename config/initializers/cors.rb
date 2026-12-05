# Be sure to restart your server when you modify this file.

# Avoid CORS issues when API is called from the frontend app.
# Handle Cross-Origin Resource Sharing (CORS) in order to accept cross-origin Ajax requests.

# Read more: https://github.com/cyu/rack-cors

require "uri"

frontend_entry = Rails.env.production? ? ENV.fetch("DAYPLATE_FRONTEND_URL") : ENV["DAYPLATE_FRONTEND_URL"].presence || "http://localhost:3000/"
frontend_url = URI.parse(frontend_entry)
allowed_scheme = Rails.env.production? ? URI::HTTPS : URI::HTTP
unless frontend_url.is_a?(allowed_scheme) && frontend_url.host.present? &&
    frontend_url.userinfo.nil? && frontend_url.query.nil? && frontend_url.fragment.nil?
  raise ArgumentError, "DAYPLATE_FRONTEND_URL must be an absolute entry URL without credentials, a query, or a fragment (HTTPS in production)"
end
Rails.application.config.x.dayplate_frontend_url = frontend_url.freeze

Rails.application.config.middleware.insert_before 0, Rack::Cors do
  allow do
    origins frontend_url.origin
    resource "*",
      headers: :any,
      methods: [ :get, :post, :put, :patch, :delete, :options, :head ],
      expose: [ "Authorization" ],
      credentials: true
  end
end
