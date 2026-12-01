class Api::V1::MealPlansController < ApplicationController
  PLAN_ASSOCIATIONS = { meal_plan_recipes: { recipe: RecipePhotoSerializer::RECIPE_ASSOCIATIONS } }.freeze

  PLAN_JSON = {
    include: {
      meal_plan_recipes: {
        include: {
          recipe: {
            include: { recipe_ingredients: { except: :nutrition_measure, include: :ingredient } }
          }
        }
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
    meal_plan = MealPlanGeneratorService.new(@user).generate_1_day_plan
    ActiveRecord::Associations::Preloader.new(records: [ meal_plan ], associations: PLAN_ASSOCIATIONS).call
    render json: plan_with_pantry_json(meal_plan, generated: true)
  rescue StandardError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  private

  def meal_plan_params
    params.require(:meal_plan).permit(:start_date, :end_date)
  end

  def plan_json(meal_plan)
    meals = meal_plan.meal_plan_recipes.index_by(&:id)
    meal_plan.as_json(PLAN_JSON).tap do |json|
      json.fetch("meal_plan_recipes").each do |meal|
        recipe = meals.fetch(meal.fetch("id")).recipe
        meal.fetch("recipe")["photo"] = RecipePhotoSerializer.new(recipe, viewer: @user).as_json
      end
    end
  end

  def plan_with_pantry_json(meal_plan, generated: false)
    pantry_items = @user.pantry_items.pluck(:name, :quantity, :unit)
    pantry_names = pantry_items.map { |name, *| name.to_s.strip.downcase }.to_set if generated
    json = plan_json(meal_plan)
    meals = json.fetch("meal_plan_recipes")
    MealPlanPantryEstimate.new(pantry_items: pantry_items).annotate!(meals)

    meals.each do |meal|
      recipe = meal.fetch("recipe")
      recipe.fetch("recipe_ingredients").each do |row|
        preview = row["pantry_preview"]
        if preview&.fetch("status") == "short" && recipe.fetch("user_id") == @user.id
          preview["can_request_swap"] = true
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
