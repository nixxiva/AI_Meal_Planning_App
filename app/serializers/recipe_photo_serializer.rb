class RecipePhotoSerializer
  RECIPE_ASSOCIATIONS = [ { recipe_ingredients: :ingredient }, { recipe_photo: { image_attachment: :blob } } ].freeze

  def initialize(recipe, viewer:)
    @recipe = recipe
    @viewer = viewer
  end

  def as_json(*)
    photo = visible_photo
    case photo&.status
    when "pending", "dispatching"
      { status: "pending" }
    when "ready"
      return { status: "failed" } unless photo.image.attached?

      {
        status: "ready",
        url: Rails.application.routes.url_helpers.photo_api_v1_recipe_path(@recipe)
      }
    when "failed"
      { status: "failed" }
    else
      { status: "unavailable" }
    end
  end

  def ready_image
    photo = visible_photo
    photo.image if photo&.ready? && photo.image.attached?
  end

  private

  def visible_photo
    return unless @recipe.user_id == @viewer.id

    photo = @recipe.recipe_photo
    photo if photo&.current_for_recipe?(@recipe)
  end
end
