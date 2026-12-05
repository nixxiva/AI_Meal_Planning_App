require "test_helper"

class DayplateConfirmationTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  test "signup sends one confirmation email" do
    email = "new-dayplate@example.test"

    assert_difference -> { confirmation_emails(email).size }, 1 do
      sign_up(email)
      assert_response :ok
    end

    assert_not User.find_by!(email: email).confirmed?
    assert_equal "/api/v1/confirmation", confirmation_link(email).path
  end

  test "confirming from the email redirects to the frontend without signing in" do
    email = "confirm-dayplate@example.test"
    sign_up(email)
    assert_response :ok
    link = confirmation_link(email)

    login(email)
    assert_response :unauthorized
    assert_nil response.headers["Authorization"]

    get link.request_uri
    assert_confirmation_redirect("confirmed")
    assert User.find_by!(email: email).confirmed?

    reset!
    login(email)
    assert_response :ok
    assert_equal frontend_url.origin, response.headers["Access-Control-Allow-Origin"]
    assert_includes response.headers["Access-Control-Expose-Headers"].to_s.downcase, "authorization"
    assert_match(/\ABearer \S+\z/, response.headers["Authorization"])

    get link.request_uri
    assert_confirmation_redirect("failed")
  end

  test "invalid or missing confirmation tokens show the same failure status" do
    get "/api/v1/confirmation", params: { confirmation_token: "invalid" }
    assert_confirmation_redirect("failed")

    get "/api/v1/confirmation"
    assert_confirmation_redirect("failed")
  end

  test "resend acknowledges valid input uniformly and sends only to a pending account" do
    pending = "pending-dayplate@example.test"
    confirmed = User.new(email: "confirmed-dayplate@example.test", password: "password123",
      first_name: "Test", last_name: "Member", role: "member")
    confirmed.skip_confirmation!
    confirmed.save!
    sign_up(pending)
    assert_response :ok

    assert_difference -> { confirmation_emails(pending).size }, 1 do
      request_resend(" #{pending.upcase} ")
    end

    assert_no_difference -> { ActionMailer::Base.deliveries.size } do
      request_resend(confirmed.email)
      request_resend("unknown-dayplate@example.test")
    end
    assert_not User.find_by!(email: pending).confirmed?
  end

  test "resend rejects invalid input without sending mail" do
    assert_no_difference -> { ActionMailer::Base.deliveries.size } do
      [ "not-an-email", "bad\u0000email@example.test", [] ].each do |email|
        post "/api/v1/confirmation", params: { user: { email: email } }, as: :json
        assert_response :unprocessable_entity
      end
    end
  end

  private

  def sign_up(email)
    post "/api/v1/signup", params: { registration: { user: { email: email, password: "password123",
      password_confirmation: "password123", first_name: "Test", last_name: "Member" } } }, as: :json
  end

  def login(email)
    post "/api/v1/login", params: { user: { email: email, password: "password123" } },
      headers: { "Origin" => frontend_url.origin }, as: :json
  end

  def request_resend(email)
    post "/api/v1/confirmation", params: { user: { email: email } }, as: :json
    assert_response :accepted
    assert_equal({ "status" => "accepted" }, response.parsed_body)
  end

  def confirmation_emails(email)
    ActionMailer::Base.deliveries.select { |mail| mail.to == [ email ] }
  end

  def confirmation_link(email)
    message = confirmation_emails(email).last
    html = message.html_part&.body&.decoded || message.body.decoded
    URI.parse(Nokogiri::HTML(html).at_css('a[href*="confirmation_token"]')["href"])
  end

  def assert_confirmation_redirect(status)
    destination = frontend_url
    destination.query = URI.encode_www_form(confirmation: status)
    assert_redirected_to destination.to_s
    assert_nil response.headers["Authorization"]
  end

  def frontend_url
    URI.parse(ENV["DAYPLATE_FRONTEND_URL"].presence || "http://localhost:3000/")
  end
end
