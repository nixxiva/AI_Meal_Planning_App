class EnergyRequirement
  # 2023 DRI, adults 19+, maintenance only. Each row already includes activity.
  # https://www.nationalacademies.org/read/26818/chapter/7
  # Intercept, age (years), height (cm), weight (kg), in hundredths of kcal/day.
  EQUATIONS = {
    "female" => {
      "inactive" => [ 58490, -701, 572, 1171 ],
      "low_active" => [ 57577, -701, 660, 1214 ],
      "active" => [ 71025, -701, 654, 1234 ],
      "very_active" => [ 51183, -701, 907, 1256 ]
    },
    "male" => {
      "inactive" => [ 75307, -1083, 650, 1410 ],
      "low_active" => [ 58147, -1083, 830, 1494 ],
      "active" => [ 100482, -1083, 652, 1591 ],
      "very_active" => [ -51788, -1083, 1561, 1911 ]
    }
  }.freeze

  def self.estimate(equation_sex:, activity_level:, age_years:, height_cm:, weight_kg:)
    factors = EQUATIONS.dig(equation_sex, activity_level)
    return unless factors && age_years.is_a?(Integer) && (19..120).cover?(age_years)
    return unless (100..250).cover?(height_cm) && (25..350).cover?(weight_kg)

    base, age, height, weight = factors
    kcal = (base + age * age_years + height * height_cm.to_d + weight * weight_kg.to_d) / 100
    kcal.round if kcal.positive?
  end
end
