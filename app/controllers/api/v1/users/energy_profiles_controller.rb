class Api::V1::Users::EnergyProfilesController < ApplicationController
  wrap_parameters false
  before_action { response.headers["Cache-Control"] = "no-store" }
  before_action :authenticate_user!, :set_user, :require_confirmation

  def show
    render json: @user.energy_profile&.summary || { status: "not_set", energy_profile: nil, estimated_daily_kcal: nil }
  rescue ActiveSupport::MessageEncryptor::InvalidMessage
    render json: { error: "Unable to read the saved estimate." }, status: :service_unavailable
  end

  def update
    values = EnergyProfile.parse(request.request_parameters["energy_profile"])
    unless values
      return render json: { error: "Check your measurements and eligibility." }, status: :unprocessable_entity
    end

    profile = @user.with_lock do
      record = @user.energy_profile || @user.build_energy_profile
      record.confirm!(values)
      record
    end
    render json: profile.summary
  end

  def destroy
    @user.with_lock { @user.energy_profile&.destroy! }
    head :no_content
  end

  private

  def require_confirmation
    head :unauthorized unless @user.confirmed?
  end
end
