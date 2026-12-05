class RecoverRecipePhotosJob < ApplicationJob
  queue_as :default

  def perform
    RecipePhoto.pending
      .where("last_enqueued_at IS NULL OR last_enqueued_at <= ?", RecipePhoto::ENQUEUE_COOLDOWN.ago)
      .find_each(&:enqueue_processing)

    RecipePhoto.dispatching
      .where(dispatched_at: ..RecipePhoto::STALE_DISPATCH.ago)
      .find_each do |photo|
        photo.reconcile_dispatch!
      rescue StandardError => error
        Rails.logger.warn("Could not recover recipe photo #{photo.id} (#{error.class})")
      end
  end
end
