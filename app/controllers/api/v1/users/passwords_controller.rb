class Api::V1::Users::PasswordsController < Devise::PasswordsController
  def create
    return super unless PilotMailAccess.enabled?

    submitted = params[:user]
    email = PilotMailAccess.normalize_email(submitted[:email]) if submitted.is_a?(ActionController::Parameters)
    deliver_reset(email)
    render json: { status: "accepted" }, status: :accepted
  end

  private

  def deliver_reset(email)
    return unless PilotMailAccess.permit_request?(email, request.remote_ip)
    return unless resource_class.exists?(email: email) && PilotMailAccess.reserve_delivery(email)

    resource_class.send_reset_password_instructions(email: email)
  rescue BrevoDelivery::DeliveryError => error
    Rails.logger.warn(error.message)
  end
end
