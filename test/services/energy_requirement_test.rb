require "test_helper"

class EnergyRequirementTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  test "all eight 2023 adult maintenance equations use cm and kg without a second activity multiplier" do
    %w[inactive low_active active very_active].each_with_index do |activity, i|
      assert_equal [ 1969, 2124, 2260, 2479 ][i], estimate("female", 25, 160, 55, activity)
      assert_equal [ 2515, 2721, 2906, 3214 ][i], estimate("male", 40, 175, 75, activity)
    end
    # National Academies, Dietary Reference Intakes for Energy, worked example.
    assert_equal 2275, estimate("female", 22, 165, 63, "low_active")
  end

  test "no silent defaults" do
    assert_nil estimate("male", 18, 170, 70, "active")
    assert_nil estimate("female", 30, 170, 70, "unsure")
    assert_nil estimate(nil, 30, 170, 70, "inactive")
    assert_nil estimate("male", 30, 170, Float::INFINITY, "active")
  end

  private

  def estimate(sex, age, height, weight, activity)
    EnergyRequirement.estimate(equation_sex: sex, age_years: age, height_cm: height, weight_kg: weight, activity_level: activity)
  end
end
