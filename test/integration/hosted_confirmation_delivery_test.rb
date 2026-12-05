require "test_helper"
require "minitest/mock"
require "net/http"

class HostedConfirmationDeliveryTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  EMAIL = "hosted-friend@example.test"
  SENDER = "mealiably@example.test"
  PASSWORD = "isolated-password"

  setup do
    @original_delivery = Devise::Mailer.delivery_method
    @original_methods = Devise::Mailer.delivery_methods
    Devise::Mailer.add_delivery_method(:brevo, BrevoDelivery, api_key: "simulated-key", sender_email: SENDER)
    Devise::Mailer.delivery_method = :brevo
  end

  teardown do
    Devise::Mailer.delivery_method = @original_delivery
    Devise::Mailer.delivery_methods = @original_methods
  end

  test "signup sends the rendered Devise message once through Brevo" do
    requests = capture_brevo do
      signup
      assert_response :ok
      assert_equal "Welcome to Mealiably. Please confirm your email.", response.parsed_body.dig("status", "message")
    end

    payload = requests.sole
    assert_equal({ "email" => SENDER, "name" => "Mealiably" }, payload.fetch("sender"))
    assert_equal [ { "email" => EMAIL } ], payload.fetch("to")
    assert_equal "Confirm your Mealiably account", payload.fetch("subject")
    assert_includes payload.fetch("htmlContent"), "Confirm your email to finish setting up your Mealiably account."
    assert_confirmation_works(payload)
  end

  test "a rejected signup email leaves one pending account that can confirm after resend" do
    requests = capture_brevo(Net::HTTPTooManyRequests.new("1.1", "429", "Provider detail")) do
      assert_difference "User.count", 1 do
        signup
        assert_response :ok
      end
    end

    assert_equal 1, requests.size
    response_data = response.parsed_body.fetch("status")
    assert_equal "retry", response_data.fetch("confirmation_delivery")
    assert_equal "Your Mealiably account was created. Request another confirmation email if you haven't received it.", response_data.fetch("message")
    refute_includes response.body, "Provider detail"
    assert_nil response.headers["Authorization"]
    assert_not User.find_by!(email: EMAIL).confirmed?

    retry_payload = capture_brevo do
      assert_no_difference "User.count" do
        request_resend(EMAIL)
      end
    end.sole

    assert_confirmation_works(retry_payload)
  end

  test "a timed out resend keeps the generic response and can be retried" do
    capture_brevo { signup }
    requests = capture_brevo(Net::ReadTimeout.new("provider timeout")) do
      request_resend(EMAIL)
      request_resend("unknown@example.test")
    end
    assert_equal 1, requests.size
    assert_not User.find_by!(email: EMAIL).confirmed?

    retry_payload = capture_brevo { request_resend(EMAIL) }.sole
    assert_confirmation_works(retry_payload)

    assert_empty capture_brevo { request_resend(EMAIL) }
  end

  private

  def signup
    post "/api/v1/signup", params: { registration: { user: { email: EMAIL, password: PASSWORD,
      password_confirmation: PASSWORD, first_name: "Hosted", last_name: "Friend" } } }, as: :json
  end

  def request_resend(email)
    post "/api/v1/confirmation", params: { user: { email: email } }, as: :json
    assert_response :accepted
    assert_equal({ "status" => "accepted" }, response.parsed_body)
  end

  def capture_brevo(outcome = Net::HTTPCreated.new("1.1", "201", "Created"))
    requests = []
    connect = ->(host, port, proxy, **options, &send_request) do
      assert_equal "api.brevo.com", host
      assert_equal 443, port
      assert_nil proxy
      assert_equal true, options.fetch(:use_ssl)
      assert options.values_at(:open_timeout, :write_timeout, :read_timeout).all?(&:positive?)
      check_request = ->(request) do
        assert_equal "POST", request.method
        assert_equal "/v3/smtp/email", request.path
        assert_equal "simulated-key", request["api-key"]
        requests << JSON.parse(request.body)
        raise outcome if outcome.is_a?(Exception)

        outcome
      end
      http = Object.new
      http.define_singleton_method(:request) { |request| check_request.call(request) }
      send_request.call(http)
    end
    Net::HTTP.stub(:start, connect) { yield }
    requests
  end

  def assert_confirmation_works(payload)
    html = payload.fetch("htmlContent")
    link = URI.parse(Nokogiri::HTML(html).at_css('a[href*="confirmation_token"]')["href"])
    assert_equal "/api/v1/confirmation", link.path
    get link.request_uri
    assert_response :redirect
    assert_equal "confirmation=confirmed", URI.parse(response.location).query
    assert User.find_by!(email: EMAIL).confirmed?
  end
end
