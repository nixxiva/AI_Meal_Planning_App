class EnergyProfile < ApplicationRecord
  belongs_to :user

  FIELDS = %w[age_years height_cm weight_kg equation_sex activity_level eligible].freeze

  def self.parse(input)
    return unless input.is_a?(Hash) && input.keys.sort == FIELDS.sort && input["eligible"] == true
    return unless input["age_years"].to_s.match?(/\A\d{1,3}\z/)
    return unless %w[height_cm weight_kg].all? { |key| input[key].to_s.match?(/\A\d{1,3}(?:\.\d{1,2})?\z/) }

    values = { age_years: input["age_years"].to_i, height_cm: input["height_cm"].to_f,
      weight_kg: input["weight_kg"].to_f, equation_sex: input["equation_sex"], activity_level: input["activity_level"] }
    values if EnergyRequirement.estimate(**values)
  end

  def confirm!(values)
    update!(encrypted_measurements: cipher.encrypt_and_sign(values, purpose: purpose), confirmed_at: Time.current)
  end

  def summary
    values = cipher.decrypt_and_verify(encrypted_measurements, purpose: purpose)
    raise ActiveSupport::MessageEncryptor::InvalidMessage unless values

    kcal = EnergyRequirement.estimate(**values.symbolize_keys) if confirmed_at > 1.year.ago
    { status: kcal ? "estimated" : "needs_review", estimated_daily_kcal: kcal,
      energy_profile: values.merge(confirmed_at: confirmed_at.iso8601) }
  end

  private

  def purpose
    "energy-profile:#{user_id}"
  end

  def cipher
    key = Rails.application.key_generator.generate_key("mealiably/energy-profile/v1", 32)
    ActiveSupport::MessageEncryptor.new(key, cipher: "aes-256-gcm", serializer: JSON)
  end
end
