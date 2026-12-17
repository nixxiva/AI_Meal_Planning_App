require "test_helper"

class EnergyProfilesTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  setup do
    @owner = User.new(email: "energy@example.test", password: "password123", role: "member", first_name: "One", last_name: "User")
    @owner.skip_confirmation!
    @owner.save!
    @base = "/api/v1/users/#{@owner.id}"
    @path = "#{@base}/energy_profile"
    token = JWT.encode({ sub: @owner.id.to_s, jti: @owner.jti, scp: "user", exp: 1.hour.from_now.to_i },
      Warden::JWTAuth.config.secret, "HS256")
    @headers = { "Authorization" => "Bearer #{token}" }
    @fields = { age_years: 25, equation_sex: "female", height_cm: 160, weight_kg: 55, activity_level: "low_active", eligible: true }
  end

  test "opt in, replace, reconfirm and erase without changing onboarding or default profiles" do
    get @path, headers: @headers, as: :json
    assert_response :success
    assert_equal "not_set", response.parsed_body["status"]
    assert_difference("EnergyProfile.count", 1) { submit }
    assert_response :success
    assert_equal 2124, response.parsed_body["estimated_daily_kcal"]
    assert_includes response.headers["Cache-Control"], "no-store"
    refute_includes EnergyProfile.first.encrypted_measurements, "weight_kg"
    assert_nil @owner.reload.onboarding_finished_at
    assert_no_difference("EnergyProfile.count") { submit(weight_kg: "63", age_years: "22", height_cm: 165) }
    get @path, headers: @headers, as: :json
    assert_equal 2275, response.parsed_body["estimated_daily_kcal"]
    assert_equal 63, response.parsed_body.dig("energy_profile", "weight_kg")
    refute_includes response.body, "eligible"
    [ @base, "#{@base}/user_profile" ].each do |path|
      get path, headers: @headers, as: :json
      assert_response :success
      refute_match(/weight_kg|energy_profile|daily_kcal/, response.body)
    end
    EnergyProfile.first.update!(confirmed_at: 13.months.ago)
    get @path, headers: @headers, as: :json
    assert_equal "needs_review", response.parsed_body["status"]
    assert_nil response.parsed_body["estimated_daily_kcal"]
    submit
    assert_equal "estimated", response.parsed_body["status"]
    delete @path, headers: @headers, as: :json
    assert_response :no_content
    assert_empty EnergyProfile.all
    assert User.exists?(@owner.id)
  end

  test "unsupported inputs cannot overwrite an estimate or supply a target" do
    submit
    previous = EnergyProfile.first.encrypted_measurements
    [ { eligible: false }, { eligible: "true" }, { eligible: nil }, { age_years: 18 }, { age_years: 19.5 },
      { weight_kg: "54kg" }, { height_cm: 1.6 }, { height_cm: [] }, { weight_kg: -1 },
      { weight_kg: "55.005" }, { activity_level: "unsure" }, { equation_sex: "unknown" },
      { estimated_daily_kcal: 611 }, { user_id: 2 } ].each do |change|
      submit(change)
      assert_response :unprocessable_entity, change.inspect
      assert_equal previous, EnergyProfile.first.encrypted_measurements
    end
    put @path, params: { energy_profile: { eligible: true } }, headers: @headers, as: :json
    assert_response :unprocessable_entity
    @owner.destroy!
    assert_empty EnergyProfile.all
  end

  test "all actions require the confirmed owner" do
    submit
    %i[get put delete].each do |verb|
      public_send(verb, @path, as: :json)
      assert_response :unauthorized
      public_send(verb, "/api/v1/users/#{@owner.id + 1}/energy_profile", headers: @headers, as: :json)
      assert_response :forbidden
    end
    @owner.update_column(:confirmed_at, nil)
    %i[get put delete].each do |verb|
      public_send(verb, @path, headers: @headers, as: :json)
      assert_response :unauthorized
    end
    assert_equal 1, EnergyProfile.count
  end

  test "unreadable measurements never leak and can still be deleted" do
    submit
    EnergyProfile.first.update!(encrypted_measurements: "invalid-ciphertext")
    get @path, headers: @headers, as: :json
    assert_response :service_unavailable
    refute_match(/invalid-ciphertext|weight_kg/, response.body)
    delete @path, headers: @headers, as: :json
    assert_response :no_content
    assert_empty EnergyProfile.all
  end

  test "measurement keys and nested malformed submissions are filtered" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    assert_equal [ "[FILTERED]" ], filter.filter(@fields.merge(energy_profile: "bad")).values.uniq
  end

  private

  def submit(change = {})
    put @path, params: { energy_profile: @fields.merge(change) }, headers: @headers, as: :json
  end
end
