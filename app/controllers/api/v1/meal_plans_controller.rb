class Api::V1::MealPlansController < ApplicationController
  PLAN_ASSOCIATIONS = { meal_plan_recipes: { recipe: RecipePhotoSerializer::RECIPE_ASSOCIATIONS } }.freeze

  MEAL_JSON = {
    include: {
      recipe: {
        include: { recipe_ingredients: { except: :nutrition_measure, include: :ingredient } }
      }
    }
  }.freeze

  before_action :authenticate_user!
  before_action :set_user

  # GET /api/v1/users/:user_id/meal_plans
  def index
    meal_plans = @user.meal_plans.includes(PLAN_ASSOCIATIONS)
    render json: meal_plans.map { |meal_plan| plan_json(meal_plan) }
  end

  # POST /api/v1/users/:user_id/meal_plans
  def create
    meal_plan = @user.meal_plans.build(meal_plan_params)

    if meal_plan.save
      render json: { message: "Meal plan created successfully", data: plan_json(meal_plan) }, status: :ok
    else
      render json: { errors: meal_plan.errors.full_messages }, status: :unprocessable_entity
    end
  end

  # GET /api/v1/users/:user_id/meal_plans/:id
  def show
    meal_plan = @user.meal_plans.includes(PLAN_ASSOCIATIONS).find_by(id: params[:id])

    if meal_plan
      render json: { status: "success", data: plan_with_pantry_json(meal_plan) }, status: :ok
    else
      render json: { error: "Meal plan doesn't exist" }, status: :not_found
    end
  end

  # DELETE /api/v1/users/:user_id/meal_plans/:id
  def destroy
    meal_plan = @user.meal_plans.find_by(id: params[:id])

    if meal_plan
      meal_plan.destroy
      render json: { status: "success", message: "Meal plan deleted successfully" }, status: :ok
    else
      render json: { error: "Meal plan not found" }, status: :not_found
    end
  end

  # POST /api/v1/users/:user_id/meal_plans/generate
  def generate
    consent = request.request_parameters.fetch("full_day_maintenance", false)
    unless [ true, false ].include?(consent)
      return render json: { error: "Choose whether to use your maintenance estimate." }, status: :unprocessable_entity
    end

    return head :unauthorized if consent && !@user.confirmed?

    key = request.headers["Idempotency-Key"]
    if key
      unless MealPlanGeneration::KEY_PATTERN.match?(key)
        return render json: { code: "invalid_idempotency_key", error: "Use a UUID for Idempotency-Key." }, status: :unprocessable_entity
      end

      generation = MealPlanGeneration.find_or_create_by!(user: @user, request_key: key.downcase) do |record|
        record.full_day_maintenance = consent
      end
      return recover_generation(generation, consent) unless generation.previously_new_record?
    end

    unless @user.allergy_reviewed?
      return reject_generation(generation, "allergy_review_required", "Review allergies in Settings before requesting recommendations.")
    end

    target = current_maintenance_estimate if consent
    if consent && !target
      return reject_generation(generation, "maintenance_unavailable", "Review your measurements in Settings before generating a full day.")
    end

    meal_plan = MealPlanGeneratorService.new(@user, target_kcal: target).generate_1_day_plan do |plan|
      generation&.record_success!(plan)
    end
    render_generated_plan(meal_plan)
  rescue MealPlanGeneratorService::MaintenanceNotMet => e
    reject_generation(generation, "maintenance_not_met", e.message)
  rescue MealFoodPolicy::UnsupportedProfile => e
    reject_generation(generation, "unsupported_food_profile", e.message)
  rescue MealPlanGeneratorService::InvalidPlan => e
    reject_generation(generation, "generation_rejected", e.message)
  rescue OpenaiService::ProviderTimeout => e
    generation&.record_failure!(MealPlanGeneration::UNCERTAIN)
    render json: { code: "generation_timeout", error: e.message }, status: :unprocessable_entity
  rescue OpenaiService::ProviderError, CloudflareWorkersAi::ConfigurationError => e
    reject_generation(generation, "generation_provider_error", e.message)
  rescue StandardError => e
    Rails.logger.error("Meal plan generation response failed (#{e.class})")
    render json: MealPlanGeneration::UNCERTAIN, status: :unprocessable_entity
  end

  # GET /api/v1/users/:user_id/meal_plans/generation_status
  def generation_status
    response.headers["Cache-Control"] = "no-store"
    key = request.headers["Idempotency-Key"]
    unless MealPlanGeneration::KEY_PATTERN.match?(key)
      return render json: { code: "invalid_idempotency_key", error: "Use a UUID for Idempotency-Key." }, status: :unprocessable_entity
    end

    generation = MealPlanGeneration.find_by(user: @user, request_key: key.downcase)
    unless generation
      return render json: { code: "generation_not_found", error: "No generation found for this key." }, status: :not_found
    end

    recover_generation(generation, generation.full_day_maintenance)
  end

  private

  def reject_generation(generation, code, message)
    details = { code: code, error: message }
    generation&.record_failure!(details)
    render json: details, status: :unprocessable_entity
  end

  def recover_generation(generation, consent)
    if generation.full_day_maintenance != consent
      return render json: { code: "idempotency_conflict", error: "That key already belongs to another generation choice." }, status: :conflict
    end
    if generation.failure
      status = generation.failure["code"] == "generation_uncertain" ? :conflict : :unprocessable_entity
      return render json: generation.failure, status: status
    end
    if generation.finished_at?
      return render_generated_plan(generation.meal_plan) if generation.meal_plan

      return render json: { code: "generation_plan_deleted", error: "The plan from this generation was deleted." }, status: :gone
    end
    if generation.created_at <= MealPlanGeneration::UNCERTAIN_AFTER.ago
      return render json: MealPlanGeneration::UNCERTAIN, status: :conflict
    end

    render json: { code: "generation_in_progress", error: "This request is still generating a plan." }, status: :conflict
  end

  def render_generated_plan(plan)
    ActiveRecord::Associations::Preloader.new(records: [ plan ], associations: PLAN_ASSOCIATIONS).call
    render json: plan_with_pantry_json(plan, generated: true)
  end

  def current_maintenance_estimate
    @user.energy_profile&.summary&.fetch(:estimated_daily_kcal)
  rescue ActiveSupport::MessageEncryptor::InvalidMessage
    nil
  end

  def meal_plan_params
    params.require(:meal_plan).permit(:start_date, :end_date)
  end

  def plan_json(meal_plan)
    meals = meal_plan.meal_plan_recipes.map do |meal|
      recipe = meal.recipe
      if recipe.user_id == @user.id
        meal.as_json(MEAL_JSON).tap do |json|
          json.fetch("recipe")["photo"] = RecipePhotoSerializer.new(recipe, viewer: @user).as_json
        end
      else
        { "id" => meal.id, "meal_type" => meal.meal_type, "recipe" => nil, "recipe_unavailable" => true }
      end
    end
    meal_plan.as_json.merge("meal_plan_recipes" => meals)
  end

  def plan_with_pantry_json(meal_plan, generated: false)
    pantry_items = @user.pantry_items.pluck(:name, :quantity, :unit)
    pantry_names = pantry_items.map { |name, *| name.to_s.strip.downcase }.to_set if generated
    json = plan_json(meal_plan)
    meals = json.fetch("meal_plan_recipes").select { |meal| meal["recipe"] }
    MealPlanPantryEstimate.new(pantry_items: pantry_items).annotate!(meals)

    meals.each do |meal|
      recipe = meal.fetch("recipe")
      recipe.fetch("recipe_ingredients").each do |row|
        preview = row["pantry_preview"]
        if preview&.fetch("status") == "short"
          preview["can_request_swap"] = @user.allergy_reviewed?
        end
        next unless generated

        name = row.dig("ingredient", "ingredient_name").to_s.strip.downcase
        row["from_pantry"] = pantry_names.include?(name)
        row["substitute"] = nil
      end
    end
    json
  end
end
