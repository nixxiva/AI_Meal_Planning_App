class RecipePhoto < ApplicationRecord
  ENQUEUE_COOLDOWN = 45.seconds
  STALE_DISPATCH = 5.minutes
  SNAPSHOT_VERSION = 2
  PHOTO_EXTENSIONS = { "image/png" => "png", "image/jpeg" => "jpg" }.freeze

  belongs_to :recipe
  has_one_attached :image

  enum :status, { pending: 0, dispatching: 1, ready: 2, failed: 3 }, default: :pending

  before_validation :capture_snapshot, on: :create
  after_create_commit :enqueue_processing

  class PilotBudget < ApplicationRecord
    self.table_name = "recipe_photo_pilot_budgets"
  end

  def self.enabled?
    dispatch_limit.positive?
  end

  def self.dispatch_limit
    return 0 unless ENV["MEAL_PHOTO_QUEUE_ENABLED"] == "1"

    Integer(ENV.fetch("MEAL_PHOTO_PILOT_MAX_ATTEMPTS", "0"), 10, exception: false) || 0
  end

  def self.snapshot_for(recipe)
    ingredients = recipe.recipe_ingredients.map do |line|
      [ line.ingredient.ingredient_name, line.quantity.to_s, line.unit.to_s ]
    end
    {
      "version" => SNAPSHOT_VERSION,
      "title" => recipe.title,
      "ingredients" => ingredients.sort,
      "instructions" => recipe.instructions.to_s
    }
  end

  def current_for_recipe?(candidate = recipe)
    current = self.class.snapshot_for(candidate)
    current = current.except("version", "instructions") unless recipe_snapshot.key?("version")
    recipe_snapshot == current
  end

  def enqueue_processing
    eligible = with_lock do
      next false unless pending? && (last_enqueued_at.nil? || last_enqueued_at <= ENQUEUE_COOLDOWN.ago)

      update!(last_enqueued_at: Time.current)
    end
    GenerateRecipePhotoJob.perform_later(id) if eligible
  rescue StandardError => error
    Rails.logger.warn("Could not enqueue recipe photo #{id} (#{error.class})")
  end

  def reserve_dispatch!
    with_lock do
      next false unless pending?

      limit = self.class.dispatch_limit
      unless limit.positive? && recipe_snapshot["version"] == SNAPSHOT_VERSION && current_for_recipe?(recipe.reload)
        failed!
        next false
      end

      PilotBudget.insert_all([ { id: 1 } ])
      budget = PilotBudget.lock.find(1)
      if budget.attempts >= limit
        failed!
        next false
      end

      budget.update!(attempts: budget.attempts + 1)
      update!(status: :dispatching, dispatched_at: Time.current)
    end
  end

  def store_image!(bytes)
    io = StringIO.new(bytes)
    content_type = Marcel::MimeType.for(io)
    extension = PHOTO_EXTENSIONS.fetch(content_type)
    io.rewind
    blob = ActiveStorage::Blob.create_and_upload!(
      key: storage_key(extension), io: io, filename: "meal.#{extension}",
      content_type: content_type, identify: false, metadata: { analyzed: true }
    )
    publish!(blob)
  end

  def reconcile_dispatch!
    return unless dispatching?

    blob = ActiveStorage::Blob.find_by(key: PHOTO_EXTENSIONS.values.map { |extension| storage_key(extension) })
    if blob
      publish!(blob)
    else
      finish_failed!
    end
  rescue ActiveStorage::FileNotFoundError, ActiveStorage::IntegrityError
    finish_failed!
    blob&.purge_later unless blob&.attachments&.exists?
  end

  private

  def capture_snapshot
    self.request_key ||= SecureRandom.uuid
    self.recipe_snapshot ||= self.class.snapshot_for(recipe)
  end

  def storage_key(extension)
    "recipe-photos/#{request_key}/meal.#{extension}"
  end

  def publish!(blob)
    blob.open { |file| raise ActiveStorage::IntegrityError unless file.size == blob.byte_size }

    with_lock do
      next unless dispatching?

      if current_for_recipe?(recipe.reload)
        image.attach(blob)
        ready!
      else
        failed!
      end
    end
    blob.purge_later unless blob.attachments.exists?
  rescue ActiveRecord::RecordNotFound
    blob.purge_later unless blob.attachments.exists?
  end

  def finish_failed!
    with_lock { failed! if dispatching? }
  rescue ActiveRecord::RecordNotFound
    nil
  end
end
