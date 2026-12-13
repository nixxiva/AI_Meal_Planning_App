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

    SINGLETON_ID = 1
    MAX_ATTEMPTS = 3

    def self.claim!(recipe_ids)
      return false unless recipe_ids.size.between?(1, MAX_ATTEMPTS) && recipe_ids.uniq.size == recipe_ids.size

      transaction do
        insert_all([ { id: SINGLETON_ID } ])
        budget = lock.find(SINGLETON_ID)
        today = Time.current.utc.to_date

        if budget.window_on.nil?
          budget.update!(window_on: today)
        elsif budget.window_on < today
          budget.assign_attributes(window_on: today, recipe_ids: [], attempts: 0)
        end

        next false unless budget.window_on == today && budget.recipe_ids.empty? && budget.attempts.zero?

        budget.update!(recipe_ids: recipe_ids)
      end
    end

    def reserve_attempt!(recipe_id, on:, limit:)
      return false unless window_on == on && recipe_ids.include?(recipe_id) && attempts < limit

      update!(attempts: attempts + 1)
    end
  end

  def self.enabled?
    dispatch_limit.positive?
  end

  def self.dispatch_limit
    return 0 unless ENV["MEAL_PHOTO_QUEUE_ENABLED"] == "1"

    configured_limit = Integer(ENV.fetch("MEAL_PHOTO_PILOT_MAX_ATTEMPTS", "0"), 10, exception: false)
    configured_limit.to_i.clamp(0, PilotBudget::MAX_ATTEMPTS)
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

      budget = PilotBudget.lock.find_by(id: PilotBudget::SINGLETON_ID)
      dispatched_at = Time.current
      unless budget&.reserve_attempt!(recipe_id, on: dispatched_at.utc.to_date, limit: limit)
        failed!
        next false
      end

      update!(status: :dispatching, dispatched_at: dispatched_at)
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
