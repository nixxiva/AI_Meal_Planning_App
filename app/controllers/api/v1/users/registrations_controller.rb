module Api
  module V1
    class Users::RegistrationsController < Devise::RegistrationsController
      respond_to :json

      before_action :sign_up_params, only: [ :create ]

      def create
        if PilotMailAccess.enabled?
          email = PilotMailAccess.normalize_email(sign_up_params[:email])
          return acknowledge_pilot_signup unless PilotMailAccess.signup_allowed?(email)
          return acknowledge_pilot_signup unless PilotMailAccess.permit_request?(email, request.remote_ip)
          return acknowledge_pilot_signup if resource_class.exists?(email: email)
        end

        super
      rescue BrevoDelivery::DeliveryError => error
        raise unless resource&.persisted?

        Rails.logger.warn(error.message)
        return acknowledge_pilot_signup if PilotMailAccess.enabled?

        respond_with(resource, confirmation_delivery: "retry")
      rescue ActiveRecord::RecordNotUnique
        raise unless PilotMailAccess.enabled? && resource && resource_class.exists?(email: resource.email)

        acknowledge_pilot_signup
      end

      private

      def acknowledge_pilot_signup
        render json: { status: { code: 200, confirmation_delivery: "check_inbox",
          message: "If this address can join Mealiably, check your inbox or request a new link." } }
      end

      def respond_with(resource, opts = {})
        return acknowledge_pilot_signup if action_name == "create" && PilotMailAccess.enabled?

        if resource.persisted?
          status = { code: 200, message: "Welcome to Mealiably. Please confirm your email.",
                     token: @token,
                     data: UserSerializer.new(resource).serializable_hash[:data][:attributes] }
          if opts[:confirmation_delivery]
            status[:confirmation_delivery] = opts[:confirmation_delivery]
            status[:message] = "Your Mealiably account was created. Request another confirmation email if you haven't received it."
          end
          render json: { status: status }

        else
          render json: {
            status: { message: "User couldn't be created successfully. #{resource.errors.full_messages.to_sentence}" }
          }, status: :unprocessable_entity
        end
      end

      def sign_up_params
        params.require(:registration).require(:user)
              .except(:role)
              .permit(:email, :password, :password_confirmation, :first_name, :last_name)
              .merge(role: User::MEMBER_ROLE)
      end
    end
  end
end
