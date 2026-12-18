require "test_helper"

class PilotMailProtectionTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false
  self.fixture_table_names = []

  FRIEND = "pilot-friend@example.test"
  OTHER = "pilot-other@example.test"
  UNINVITED = "pilot-uninvited@example.test"
  PUBLIC_ADDRESSES = Array.new(11) { |index| "public-signup-#{index}@example.test" }.freeze
  PASSWORD = "isolated-pilot-password"

  class LocalDelivery
    def initialize(settings)
      @messages = settings.fetch(:messages)
      @should_fail = settings.fetch(:should_fail)
    end

    def deliver!(mail)
      @messages << mail
      raise BrevoDelivery::DeliveryError, "Simulated provider failure" if @should_fail.call
    end
  end

  setup do
    @config = Rails.configuration.x
    @original_emails = @config.dayplate_pilot_emails
    @original_limit = @config.dayplate_pilot_mail_limit
    @original_mode = @config.dayplate_signup_mode
    @config.dayplate_pilot_emails = Set[FRIEND, OTHER]
    @config.dayplate_pilot_mail_limit = 30
    @config.dayplate_signup_mode = "invite_only"
    @original_delivery = Devise::Mailer.delivery_method
    @original_methods = Devise::Mailer.delivery_methods
    @messages = Queue.new
    Devise::Mailer.add_delivery_method(:pilot_test, LocalDelivery, messages: @messages, should_fail: -> { @provider_failed })
    Devise::Mailer.delivery_method = :pilot_test
  end

  teardown do
    Devise::Mailer.delivery_method = @original_delivery
    Devise::Mailer.delivery_methods = @original_methods
    @config.dayplate_pilot_emails = @original_emails
    @config.dayplate_pilot_mail_limit = @original_limit
    @config.dayplate_signup_mode = @original_mode
    User.where(email: [ FRIEND, OTHER, UNINVITED, *PUBLIC_ADDRESSES ]).delete_all
    PilotMailWindow.delete_all
  end

  test "public signup without a roster has no account cap and requires email confirmation" do
    @config.dayplate_signup_mode = "public"
    @config.dayplate_pilot_emails = Set.new
    PUBLIC_ADDRESSES.each_with_index do |email, index|
      client = ActionDispatch::Integration::Session.new(Rails.application)
      client.remote_addr = "192.0.2.#{index + 100}"
      assert_equal "check_inbox", signup(email, client: client).parsed_body.dig("status", "confirmation_delivery")
    end

    assert_equal 11, User.where(email: PUBLIC_ADDRESSES, confirmed_at: nil, role: "member").count
    email = PUBLIC_ADDRESSES.first
    post "/api/v1/login", params: { user: { email: email, password: PASSWORD } }, as: :json
    assert_response :unauthorized

    confirmation_token = token_from(@messages.pop(true), "confirmation_token")
    get "/api/v1/confirmation", params: { confirmation_token: confirmation_token }
    assert_response :redirect
    assert_equal "confirmed", Rack::Utils.parse_query(URI.parse(response.location).query)["confirmation"]
    post "/api/v1/login", params: { user: { email: email, password: PASSWORD } }, as: :json
    assert_response :success
    assert_match(/\ABearer \S+\z/, response.headers.fetch("Authorization"))
  end

  test "new public accounts can confirm and recover after signup returns to invite only" do
    @config.dayplate_signup_mode = "public"
    @provider_failed = true
    assert_equal "check_inbox", signup(UNINVITED).parsed_body.dig("status", "confirmation_delivery")
    assert_equal [ UNINVITED ], @messages.pop(true).to

    @config.dayplate_signup_mode = "invite_only"
    @provider_failed = false
    assert_equal 200, signup(PUBLIC_ADDRESSES.first).status
    assert_not User.exists?(email: PUBLIC_ADDRESSES.first)
    assert_generic_acceptance(resend(UNINVITED))
    assert_empty @messages

    travel 61.seconds
    assert_generic_acceptance(resend(UNINVITED))
    confirmation_token = token_from(@messages.pop(true), "confirmation_token")
    assert User.confirm_by_token(confirmation_token).confirmed?
    travel 61.seconds
    assert_generic_acceptance(reset_email(UNINVITED))
    assert_equal [ UNINVITED ], @messages.pop(true).to
    assert_empty @messages
  end

  test "public signup shares the existing request budget with confirmation and reset" do
    @config.dayplate_signup_mode = "public"
    @config.dayplate_pilot_emails = Set.new
    5.times do
      assert_generic_acceptance(resend(OTHER))
      assert_generic_acceptance(reset_email(OTHER))
    end
    assert_equal "check_inbox", signup(UNINVITED).parsed_body.dig("status", "confirmation_delivery")
    assert_not User.exists?(email: UNINVITED)
    assert_empty @messages

    travel 15.minutes + 1.second
    assert_equal "check_inbox", signup(UNINVITED).parsed_body.dig("status", "confirmation_delivery")
    assert User.exists?(email: UNINVITED)
    assert_equal [ UNINVITED ], @messages.pop(true).to
  end

  test "public signup reserves only one project delivery across concurrent requests" do
    @config.dayplate_signup_mode = "public"
    @config.dayplate_pilot_emails = Set.new
    @config.dayplate_pilot_mail_limit = 1
    addresses = [ UNINVITED, PUBLIC_ADDRESSES.first ]
    replies = simultaneous { |client, index| signup(addresses.fetch(index), client: client) }
    assert replies.all? { |reply| reply.status == 200 && reply.parsed_body.dig("status", "confirmation_delivery") == "check_inbox" }
    assert_equal 2, User.where(email: addresses, confirmed_at: nil).count
    assert_includes addresses, @messages.pop(true).to.sole
    assert_empty @messages
  end

  test "production signup is neutral and does not create an uninvited account" do
    create_confirmed(OTHER)
    rejected = signup(UNINVITED)
    known = signup(OTHER)
    accepted = signup(" #{FRIEND.upcase} ")
    duplicate = signup(FRIEND)

    assert_equal [ 200 ], [ rejected, known, accepted, duplicate ].map(&:status).uniq
    assert_equal [ accepted.parsed_body ], [ rejected, known, accepted, duplicate ].map(&:parsed_body).uniq
    assert_equal "check_inbox", accepted.parsed_body.dig("status", "confirmation_delivery")
    assert_equal "If this address can join Mealiably, check your inbox or request a new link.", accepted.parsed_body.dig("status", "message")
    assert_not User.exists?(email: UNINVITED)
    assert_not User.find_by!(email: FRIEND).confirmed?
    assert_equal [ FRIEND ], @messages.pop(true).to
    assert_empty @messages
  end

  test "simultaneous signups create one account with a working confirmation link" do
    replies = simultaneous { |client| signup(FRIEND, client: client) }
    assert replies.all? { |reply| reply.status == 200 && reply.parsed_body == replies.first.parsed_body }
    assert_equal 1, User.where(email: FRIEND).count
    assert User.confirm_by_token(token_from(@messages.pop(true), "confirmation_token")).confirmed?
    assert_empty @messages
  end

  test "simultaneous signups for different addresses share the project cap" do
    @config.dayplate_pilot_mail_limit = 1
    addresses = [ FRIEND, OTHER ]
    replies = simultaneous { |client, index| signup(addresses.fetch(index), client: client) }
    assert replies.all? { |reply| reply.status == 200 && reply.parsed_body == replies.first.parsed_body }
    assert_equal 2, User.where(email: addresses, confirmed_at: nil).count
    assert_includes addresses, @messages.pop(true).to.sole
    assert_empty @messages
  end

  test "simultaneous resets share one slot and cannot replace the delivered token" do
    create_confirmed(FRIEND)
    replies = simultaneous { |client| reset_email(FRIEND, client: client) }
    replies.each { |reply| assert_generic_acceptance(reply) }
    assert_generic_acceptance(reset_email(OTHER))
    assert_generic_acceptance(reset_email(UNINVITED))
    reset_mail = @messages.pop(true)
    assert_equal "Reset your Mealiably password", reset_mail.subject
    assert_includes reset_mail.body.decoded, "Use this link to reset your Mealiably password."
    reset_token = token_from(reset_mail, "reset_password_token")
    assert_empty @messages

    reset_user = User.reset_password_by_token(reset_password_token: reset_token,
      password: "changed-pilot-password", password_confirmation: "changed-pilot-password")
    assert_empty reset_user.errors
    assert reset_user.valid_password?("changed-pilot-password")
  end

  test "password provider failure is generic and still enforces the cooldown" do
    user = create_confirmed(FRIEND)
    @provider_failed = true
    assert_generic_acceptance(reset_email(FRIEND))
    assert_generic_acceptance(reset_email(OTHER))
    assert_equal [ FRIEND ], @messages.pop(true).to
    original_token = user.reload.reset_password_token
    assert original_token.present?

    @provider_failed = false
    assert_generic_acceptance(reset_email(FRIEND))
    assert_equal original_token, user.reload.reset_password_token
    assert_empty @messages

    travel 61.seconds
    assert_generic_acceptance(reset_email(FRIEND))
    assert_equal [ FRIEND ], @messages.pop(true).to
    assert_not_equal original_token, user.reload.reset_password_token
  end

  test "failed delivery counts toward the shared cooldown and project cap" do
    @config.dayplate_pilot_mail_limit = 1
    @provider_failed = true
    failed = signup(FRIEND)
    assert_equal 200, failed.status
    assert_equal signup(UNINVITED).parsed_body, failed.parsed_body
    assert_equal [ FRIEND ], @messages.pop(true).to
    assert_not User.find_by!(email: FRIEND).confirmed?
    assert_generic_acceptance(resend(FRIEND))
    assert_generic_acceptance(reset_email(FRIEND))
    assert_empty @messages

    @provider_failed = false
    travel 61.seconds
    assert_generic_acceptance(resend(FRIEND))
    assert_equal 200, signup(OTHER).status
    assert User.exists?(email: OTHER)
    assert_empty @messages

    travel 24.hours
    assert_generic_acceptance(resend(FRIEND))
    assert User.confirm_by_token(token_from(@messages.pop(true), "confirmation_token")).confirmed?
  end

  test "an approved source IP cap is shared by all three entry points" do
    5.times do
      assert_generic_acceptance(resend(OTHER))
      assert_generic_acceptance(reset_email(OTHER))
    end

    assert_equal 200, signup(FRIEND).status
    assert_not User.exists?(email: FRIEND)
    assert_empty @messages

    other_client = ActionDispatch::Integration::Session.new(Rails.application)
    other_client.remote_addr = "192.0.2.33"
    assert_equal 200, signup(FRIEND, client: other_client).status
    assert User.exists?(email: FRIEND)
    assert_equal [ FRIEND ], @messages.pop(true).to
  end

  test "pilot profile changes cannot send confirmation to a new address" do
    user = create_confirmed(FRIEND)
    token = JWT.encode({ sub: user.id.to_s, jti: user.jti, scp: "user", exp: 1.hour.from_now.to_i },
      Rails.application.credentials.devise_jwt_secret_key!, "HS256")
    patch "/api/v1/users/#{user.id}/user_profile", params: { user: { email: UNINVITED } },
      headers: { "Authorization" => "Bearer #{token}" }, as: :json
    assert_response :unprocessable_entity
    assert_equal FRIEND, user.reload.email
    assert_nil user.unconfirmed_email
    assert_empty @messages
  end

  private

  def signup(email, client: self)
    client.post "/api/v1/signup", params: { registration: { user: { email: email, password: PASSWORD,
      password_confirmation: PASSWORD, first_name: "Pilot", last_name: "Friend" } } }, as: :json
    client.response
  end

  def resend(email)
    post "/api/v1/confirmation", params: { user: { email: email } }, as: :json
    response
  end

  def reset_email(email, client: self)
    client.post "/api/v1/password", params: { user: { email: email } }, as: :json
    client.response
  end

  def assert_generic_acceptance(reply)
    assert_equal 202, reply.status
    assert_equal({ "status" => "accepted" }, reply.parsed_body)
  end

  def simultaneous
    ready = Queue.new
    start = Queue.new
    threads = 2.times.map do |index|
      Thread.new do
        client = ActionDispatch::Integration::Session.new(Rails.application)
        ready << true
        start.pop
        yield client, index
      end
    end
    threads.size.times { ready.pop }
    threads.size.times { start << true }
    threads.map(&:value)
  ensure
    threads&.each(&:join)
  end

  def token_from(message, parameter)
    html = (message.html_part || message).body.decoded
    link = Nokogiri::HTML(html).at_css("a[href*='#{parameter}']")["href"]
    Rack::Utils.parse_query(URI.parse(link).query).fetch(parameter)
  end

  def create_confirmed(email)
    User.new(email: email, password: PASSWORD, role: "member", first_name: "Known", last_name: "Friend").tap do |user|
      user.skip_confirmation!
      user.save!
    end
  end
end
