class Api::V1::Users::ConfirmationsController < Devise::ConfirmationsController
  def create
    email = resend_email
    return render json: { error: "Enter a valid email address." }, status: :unprocessable_entity unless email

    deliver_confirmation(email)
    render json: { status: "accepted" }, status: :accepted
  end

  def show
    token = params[:confirmation_token]
    confirmed = token.is_a?(String) && resource_class.confirm_by_token(token).errors.empty?
    destination = Rails.application.config.x.dayplate_frontend_url.dup
    destination.query = URI.encode_www_form(confirmation: confirmed ? "confirmed" : "failed")
    redirect_to destination.to_s, allow_other_host: true
  end

  private

  def deliver_confirmation(email)
    if PilotMailAccess.enabled?
      return unless PilotMailAccess.permit_request?(email, request.remote_ip)

      user = resource_class.find_by(email: email, confirmed_at: nil)
      return unless user && !user.pending_reconfirmation? && PilotMailAccess.reserve_delivery(email)

      user.send_confirmation_instructions
    else
      resource_class.find_by(email: email, confirmed_at: nil)&.send_confirmation_instructions
    end
  rescue BrevoDelivery::DeliveryError => error
    Rails.logger.warn(error.message)
  end

  def resend_email
    user = params[:user]
    return unless user.is_a?(ActionController::Parameters)

    email = user[:email]
    return unless email.is_a?(String) && !email.match?(/[[:cntrl:]]/)

    normalized = email.strip.downcase
    normalized if Devise.email_regexp.match?(normalized)
  end
end
