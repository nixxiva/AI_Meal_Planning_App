class User < ApplicationRecord
  MEMBER_ROLE = "member".freeze

  include Devise::JWT::RevocationStrategies::JTIMatcher
  # Include default devise modules. Others available are:
  # :confirmable, :lockable, :timeoutable, :trackable and :omniauthable
  devise :database_authenticatable, :registerable,
        :recoverable, :rememberable, :validatable, :confirmable,
        :jwt_authenticatable, jwt_revocation_strategy: self

  has_many :dietary_preferences, dependent: :destroy
  has_many :allergies, dependent: :destroy
  has_many :disliked_ingredients, dependent: :destroy
  has_many :meal_plans, dependent: :destroy
  has_many :recipes, dependent: :destroy
  has_many :ratings, dependent: :destroy
  has_many :meal_logs, dependent: :destroy
  has_many :pantry_items, dependent: :destroy
  has_one :energy_profile, dependent: :destroy
  belongs_to :health_goal, optional: true

  # use nested attributes in controller and for destroy attributee
  accepts_nested_attributes_for :allergies, allow_destroy: true
  accepts_nested_attributes_for :disliked_ingredients, allow_destroy: true
  accepts_nested_attributes_for :dietary_preferences, allow_destroy: true

  def active_diet_names
    dietary_preferences.pluck(:pref_name).reject { |name| MealFoodPolicy.no_diet?(name) }
  end

  def allergy_reviewed?
    allergy_status == "none" || allergy_status == "listed"
  end

  # Serialize the declaration with its rows. An older form must not clear
  # a newly reported unlisted allergy on another device.
  def save_food_profile(attributes, submitted)
    with_lock do
      self.onboarding_finished_at ||= Time.current if submitted[:onboarding_finished] == true
      assign_attributes(attributes)
      if submitted.key?(:allergy_status)
        choice = submitted[:allergy_status]
        remaining = allergies.reject(&:marked_for_destruction?)
        unless valid_allergy_choice?(choice, remaining, submitted[:resolve_allergy_review] == true)
          errors.add(:base, :allergy_review_required, message: "Review and confirm your allergy choices in Settings.")
          next false
        end
        self.allergy_status = choice
      elsif attributes.key?(:allergies_attributes)
        reconcile_allergies(allergies.any? { |row| !row.marked_for_destruction? })
      end
      save
    end
  end

  def reconcile_allergies(has_entries)
    self.allergy_status = "listed" if allergy_status == "none" && has_entries
    self.allergy_status = "unanswered" if allergy_status == "listed" && !has_entries
  end

  # one or more rule

  validates :email, presence: true, uniqueness: true
  validates :first_name, :last_name, :role, presence: true
  validates :role, inclusion: { in: [ MEMBER_ROLE, "admin" ] }, if: :will_save_change_to_role?
  validate :keep_hosted_email, on: :update, if: -> { PilotMailAccess.enabled? && will_save_change_to_email? }

  # jti
  before_create :set_jti

  private

  def valid_allergy_choice?(choice, remaining, resolving)
    return true if choice == "needs_review"
    return false if allergy_status == "needs_review" && !resolving
    return remaining.empty? if choice == "none"

    choice == "listed" && remaining.any? && remaining.all? { |row| MealFoodPolicy.allergy_rule(row.allergy_name) }
  end

  def send_on_create_confirmation_instructions
    if PilotMailAccess.enabled?
      return unless PilotMailAccess.signup_allowed?(email) && PilotMailAccess.reserve_delivery(email)
    end

    super
  end

  def keep_hosted_email
    errors.add(:email, "cannot be changed on hosted Mealiably accounts")
  end

  # jti
  def set_jti
    self.jti ||= SecureRandom.uuid
  end

  def has_at_least_one_dietary_preference
    if @user.confirmed? && dietary_preferences.empty?
      errors.add(:base, "User must select at least one dietary preference")
    end
  end
end
