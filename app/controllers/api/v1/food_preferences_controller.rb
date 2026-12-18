class Api::V1::FoodPreferencesController < ApplicationController
  before_action :authenticate_user!

  def options
    return head :unauthorized unless current_user.confirmed?

    render json: MealFoodPolicy.options
  end
end
