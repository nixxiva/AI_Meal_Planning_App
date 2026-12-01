# Be sure to restart your server when you modify this file.

# Avoid CORS issues when API is called from the frontend app.
# Handle Cross-Origin Resource Sharing (CORS) in order to accept cross-origin Ajax requests.

# Read more: https://github.com/cyu/rack-cors

require "uri"

frontend_url = URI.parse(ENV["DAYPLATE_FRONTEND_URL"].presence || "http://localhost:3000/")
unless frontend_url.is_a?(URI::HTTP) && frontend_url.host.present? &&
    frontend_url.userinfo.nil? && frontend_url.query.nil? && frontend_url.fragment.nil?
  raise ArgumentError, "DAYPLATE_FRONTEND_URL must be an absolute HTTP(S) entry URL without credentials, a query, or a fragment"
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
