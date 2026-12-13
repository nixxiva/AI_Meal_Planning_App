require "test_helper"
require "active_support/configuration_file"
require "base64"
require "minitest/mock"
require "stringio"

class SupabasePhotoStorageTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  PROJECT = "exampleproject"
  ENDPOINT = "https://#{PROJECT}.storage.supabase.co/storage/v1/s3"
  EMAIL = "storage-probe@example.test"
  PASSWORD = "fake-test-password"
  PHOTO = "synthetic photo bytes".b.freeze
  KEY = "recipe-photos/test/meal.png"

  test "the configured photo adapter signs uploads and reads with a renewed Supabase session" do
    travel_to Time.utc(2026, 12, 12, 1) do
      capture_auth(session_response(1), session_response(2), session_response(3)) do |requests|
        service = photo_service
        assert_empty requests, "configuring Rails storage should work while Supabase Auth is offline"
        sdk = service.client.client
        sdk.stub_responses(:get_object, body: PHOTO)
        checksum = ActiveStorage.checksum_implementation.base64digest(PHOTO)
        service.upload(KEY, StringIO.new(PHOTO), checksum: checksum, content_type: "image/png")
        assert_equal "access-1", signed_token(sdk)
        assert_equal PHOTO, service.download(KEY)
        assert_equal 1, requests.size

        travel 590.seconds
        assert_equal PHOTO, service.download(KEY)
        assert_equal "access-2", signed_token(sdk)
        assert_equal [ "refresh_token", { "refresh_token" => "refresh-1" } ], requests.last

        travel 590.seconds
        assert_equal PHOTO, service.download(KEY)
        assert_equal "access-3", signed_token(sdk)
        assert_equal [ "refresh_token", { "refresh_token" => "refresh-2" } ], requests.last
        assert_equal [ "password", { "email" => EMAIL, "password" => PASSWORD } ], requests.first
        assert_equal 3, requests.size
      end
    end
  end

  test "a new Rails storage service signs in again without the previous process session" do
    capture_auth(session_response(1), session_response(2)) do |requests|
      prior_service = photo_service
      prior_service.exist?(KEY)
      restarted_service = photo_service
      restarted_service.exist?(KEY)

      assert_equal "access-1", signed_token(prior_service.client.client)
      assert_equal "access-2", signed_token(restarted_service.client.client)
      assert_equal %w[password password], requests.map(&:first)
    end
  end

  test "a transient renewal failure keeps a valid token and retries once storage is needed after expiry" do
    travel_to Time.utc(2026, 12, 12, 1) do
      capture_auth(session_response(1), error_response(503), error_response(429), session_response(2)) do |requests|
        service = photo_service
        sdk = service.client.client
        service.exist?(KEY)

        travel 590.seconds
        service.exist?(KEY)
        service.exist?(KEY)
        assert_equal "access-1", signed_token(sdk)
        assert_equal 2, requests.size

        travel 11.seconds
        error = assert_raises(SupabasePhotoCredentials::Unavailable) { service.exist?(KEY) }
        assert_equal "Supabase photo storage authentication failed (HTTP 429)", error.message
        assert_raises(SupabasePhotoCredentials::Unavailable) { service.exist?(KEY) }
        assert_equal 3, requests.size

        travel 10.seconds
        service.exist?(KEY)
        assert_equal "access-2", signed_token(sdk)
        assert_equal %w[password refresh_token refresh_token refresh_token], requests.map(&:first)
      end
    end
  end

  test "an invalidated refresh token triggers one new password sign-in" do
    travel_to Time.utc(2026, 12, 12, 1) do
      capture_auth(session_response(1), error_response(400, error_code: "refresh_token_not_found"), session_response(2)) do |requests|
        service = photo_service
        service.exist?(KEY)
        travel 590.seconds
        service.exist?(KEY)
        assert_equal "access-2", signed_token(service.client.client)
        assert_equal %w[password refresh_token password], requests.map(&:first)
      end
    end
  end

  test "concurrent photo requests share a single renewal within the adapter" do
    travel_to Time.utc(2026, 12, 12, 1) do
      capture_auth(session_response(1), session_response(2)) do |requests|
        service = photo_service
        service.exist?(KEY)
        travel 590.seconds

        threads = Array.new(4) { Thread.new { service.exist?(KEY) } }
        threads.each(&:value)
        assert_equal %w[password refresh_token], requests.map(&:first)
        signed_tokens = service.client.client.api_requests.last(4).map do |entry|
          entry.fetch(:context).http_request.headers["X-Amz-Security-Token"]
        end
        assert_equal [ "access-2" ] * 4, signed_tokens
      end
    end
  end

  test "a malformed session fails without disclosing the provider response" do
    capture_auth(http_response(Net::HTTPOK, 200, "untrusted-token-data")) do
      error = assert_raises(SupabasePhotoCredentials::Unavailable) { photo_service.exist?(KEY) }
      assert_equal "Supabase photo storage returned an invalid session", error.message
      assert_nil error.cause
    end
  end

  test "session mode rejects unsafe endpoints and incorrect credential scope before HTTP" do
    capture_auth do |requests|
      invalid_endpoints = [ nil, "http://#{PROJECT}.storage.supabase.co/storage/v1/s3",
                            "https://#{PROJECT}.storage.supabase.co.example.test/storage/v1/s3", "#{ENDPOINT}?extra=1" ]
      invalid_endpoints.each do |endpoint|
        assert_raises(ArgumentError) { photo_service("MEAL_PHOTO_S3_ENDPOINT" => endpoint) }
      end

      assert_raises(ArgumentError) { photo_service("MEAL_PHOTO_SUPABASE_ANON_KEY" => anon_key("service_role")) }
      assert_raises(ArgumentError) { photo_service("MEAL_PHOTO_SUPABASE_ANON_KEY" => anon_key("anon", "anotherproject")) }
      assert_raises(ArgumentError) { photo_service("MEAL_PHOTO_SUPABASE_PASSWORD" => nil) }
      assert_raises(ArgumentError) { photo_service("MEAL_PHOTO_S3_AUTH" => "unexpected") }
      assert_empty requests
    end
  end

  test "the existing static S3 configuration works with session auth disabled" do
    capture_auth do |requests|
      service = photo_service("MEAL_PHOTO_S3_AUTH" => nil)
      assert_instance_of ActiveStorage::Service::S3Service, service
      service.exist?(KEY)
      assert_empty requests
    end
  end

  private

  def photo_service(overrides = {})
    settings = {
      "MEAL_PHOTO_BUCKET" => "private-recipe-photos",
      "MEAL_PHOTO_S3_ENDPOINT" => ENDPOINT,
      "MEAL_PHOTO_S3_AUTH" => "supabase_session",
      "AWS_REGION" => "ap-northeast-1",
      "MEAL_PHOTO_SUPABASE_ANON_KEY" => anon_key,
      "MEAL_PHOTO_SUPABASE_EMAIL" => EMAIL,
      "MEAL_PHOTO_SUPABASE_PASSWORD" => PASSWORD
    }.merge(overrides)
    previous = settings.keys.index_with { |key| ENV[key] }
    ENV.update(settings)
    configuration = ActiveSupport::ConfigurationFile.parse(Rails.root.join("config/storage.yml"))
    configuration.fetch("meal_photo_bucket")["stub_responses"] = true
    ActiveStorage::Service.configure(:meal_photo_bucket, configuration)
  ensure
    ENV.update(previous)
  end

  def anon_key(role = "anon", project = PROJECT)
    "header.#{Base64.urlsafe_encode64(JSON.generate(role: role, ref: project), padding: false)}.signature"
  end

  def signed_token(sdk)
    sdk.api_requests.last.fetch(:context).http_request.headers["X-Amz-Security-Token"]
  end

  def capture_auth(*responses)
    requests = []
    transport = lambda do |host, port, proxy, **options, &send_request|
      assert_equal "#{PROJECT}.supabase.co", host
      assert_equal 443, port
      assert_nil proxy
      assert options.fetch(:use_ssl)
      assert_equal 0, options.fetch(:max_retries)
      http = Object.new
      http.define_singleton_method(:request) do |request|
        requests << [ URI.decode_www_form(request.uri.query).to_h.fetch("grant_type"), JSON.parse(request.body) ]
        responses.shift || raise("Unexpected auth request")
      end
      send_request.call(http)
    end
    Net::HTTP.stub(:start, transport) { yield requests }
  end

  def session_response(number)
    http_response(Net::HTTPOK, 200, JSON.generate(access_token: "access-#{number}",
      refresh_token: "refresh-#{number}", expires_in: 600))
  end

  def error_response(status_code, error_code: nil)
    http_response(Net::HTTPClientError, status_code, JSON.generate(error_code: error_code,
      message: "provider debugging text"))
  end

  def http_response(type, status, body)
    type.new("1.1", status.to_s, "").tap do |response|
      response.body = body
      response.instance_variable_set(:@read, true)
    end
  end
end
