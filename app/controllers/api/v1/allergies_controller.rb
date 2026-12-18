class Api::V1::AllergiesController < ApplicationController
  before_action :authenticate_user!
  before_action :set_user
  before_action :require_confirmed_user!
  before_action :set_allergy, only: :destroy

  def index
    render json: @user.allergies.order(:id).map { |item| item.attributes.slice("id", "allergy_name") }
  end

  def create
    item = @user.with_lock do
      record = @user.allergies.create(allergy_params)
      sync_status if record.persisted?
      record
    end
    if item.persisted?
      render json: item.attributes.slice("id", "allergy_name"), status: :created
    else
      render json: { errors: item.errors.full_messages }, status: :unprocessable_entity
    end
  end

  def destroy
    @user.with_lock do
      @allergy.destroy!
      sync_status
    end
    head :no_content
  end

  private

  def sync_status
    @user.reconcile_allergies(@user.allergies.exists?)
    @user.save! if @user.will_save_change_to_allergy_status?
  end

  def set_user
    unless params[:user_id] == current_user.id.to_s
      render json: { error: "Unauthorized access" }, status: :forbidden
      return
    end
    @user = current_user
  end

  def require_confirmed_user!
    render json: { error: "User email not confirmed" }, status: :unauthorized unless current_user.confirmed?
  end

  def set_allergy
    @allergy = @user.allergies.find(params[:id])
  end

  def allergy_params
    params.require(:allergy).permit(:allergy_name)
  end
end
