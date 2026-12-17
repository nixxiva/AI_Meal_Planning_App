class MealPlanGeneration < ApplicationRecord
  KEY_PATTERN = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i
  UNCERTAIN_AFTER = 2.minutes
  UNCERTAIN = { code: "generation_uncertain", error: "Check Saved Plans before starting another generation." }.freeze

  belongs_to :user
  belongs_to :meal_plan, optional: true

  def record_success!(plan)
    update!(meal_plan: plan, finished_at: Time.current)
  end

  def record_failure!(result)
    update!(failure: result, finished_at: Time.current)
  end
end
