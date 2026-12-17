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

  # one or more rule

  validates :email, presence: true, uniqueness: true
  validates :first_name, :last_name, :role, presence: true
  validates :role, inclusion: { in: [ MEMBER_ROLE, "admin" ] }, if: :will_save_change_to_role?
  validate :keep_pilot_email, on: :update, if: -> { PilotMailAccess.enabled? && will_save_change_to_email? }

  # jti
  before_create :set_jti

  private

  def send_on_create_confirmation_instructions
    super if !PilotMailAccess.enabled? || PilotMailAccess.reserve_delivery(email)
  end

  def keep_pilot_email
    errors.add(:email, "cannot be changed during the Mealiably pilot")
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
