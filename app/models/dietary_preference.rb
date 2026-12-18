class DietaryPreference < ApplicationRecord
  belongs_to :user

  validates :pref_name, presence: true, uniqueness: { scope: :user_id }
  validate if: :will_save_change_to_pref_name? do
    if pref_name.present? && !MealFoodPolicy.diet_rule(pref_name)
      errors.add(:base, :unsupported_food_profile, message: MealFoodPolicy::DIET_ERROR)
    end
  end
end
