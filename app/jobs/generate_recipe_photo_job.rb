class GenerateRecipePhotoJob < ApplicationJob
  queue_as :meal_photos

  def perform(photo_id)
    photo = RecipePhoto.find_by(id: photo_id)
    return unless photo&.reserve_dispatch!

    begin
      bytes = MealPhotoImageService.new.generate(photo.recipe_snapshot)
      photo.store_image!(bytes)
    rescue StandardError => error
      Rails.logger.warn("Recipe photo #{photo_id} failed (#{error.class})")
      photo.reconcile_dispatch!
    end
  end
end
