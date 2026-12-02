module Api
  module V1
    class Users::RegistrationsController < Devise::RegistrationsController
      respond_to :json

      before_action :sign_up_params, only: [ :create ]

      def create
        super
      rescue BrevoDelivery::DeliveryError => error
        raise unless resource&.persisted?

        Rails.logger.warn(error.message)
        respond_with(resource, confirmation_delivery: "retry")
      end

      private

      def respond_with(resource, opts = {})
        if resource.persisted?
          status = { code: 200, message: "Signed up successfully. Please confirm your email.",
                     token: @token,
                     data: UserSerializer.new(resource).serializable_hash[:data][:attributes] }
          if opts[:confirmation_delivery]
            status[:confirmation_delivery] = opts[:confirmation_delivery]
            status[:message] = "Account created. Request another confirmation email if you haven't received it."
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
