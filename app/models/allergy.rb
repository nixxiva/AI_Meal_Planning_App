class Allergy < ApplicationRecord
  belongs_to :user

  validates :allergy_name, presence: true, uniqueness: { scope: :user_id }
  validate if: :will_save_change_to_allergy_name? do
    if allergy_name.present? && !MealFoodPolicy.allergy_rule(allergy_name)
      errors.add(:base, :unsupported_food_profile, message: MealFoodPolicy::ALLERGY_ERROR)
    end
  end
end
