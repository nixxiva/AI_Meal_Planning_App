class MealPlanEnergy
  UNAVAILABLE = NutritionService::TOTAL_KEYS.index_with(nil).merge(nutrition_available: false).freeze

  def self.accepted_range(target_kcal)
    margin = target_kcal.to_d / 10
    (target_kcal - margin)..(target_kcal + margin)
  end

  def issue_for(meals, target_kcal:)
    portions = {}
    day = measure_day(meals) { |slot, kcal| portions[slot] = kcal }
    total = day.fetch(:total_calories)
    unless total
      return { path: "day", code: "energy_unavailable",
        hint: "Use verified foods with explicit preparation and amounts in grams. Do not guess missing weights." }
    end

    # Compare before display rounding. Decimal conversion drops float noise at the inclusive edges.
    measured_total = total.to_d
    return if self.class.accepted_range(target_kcal).cover?(measured_total)

    difference = measured_total - target_kcal
    low = difference.negative?
    breakdown = MealPlanRecipe.meal_types.keys.map { |slot| "#{slot} #{portions.fetch(slot).round} kcal" }.join(", ")
    { path: "day", code: low ? "energy_low" : "energy_high",
      hint: "The day totals about #{total.round} kcal (#{breakdown}). " \
        "#{low ? 'Increase' : 'Reduce'} the daily total by about #{difference.abs.round} kcal to reach #{target_kcal} kcal. " \
        "Balance portions across meals and match the steps to the new amounts." }
  end

  # Assess the three proposed portions before creating any ingredients. Leave
  # step validation to MealPlanValidator and rounding to the response boundary.
  def assess(meals)
    measure_day(meals)
  end

  private

  def measure_day(meals)
    return UNAVAILABLE unless meals.is_a?(Array) && meals.size == 3

    remaining = MealPlanRecipe.meal_types.keys
    nutrition = NutritionService.new
    totals = meals.flat_map do |meal|
      return UNAVAILABLE unless meal.is_a?(Hash) && !meal["recipe_unavailable"]

      slot = meal["meal_type"]
      return UNAVAILABLE unless slot.is_a?(String) && remaining.delete(slot.downcase)

      recipe = meal["recipe"]
      foods = recipe["ingredients"] if recipe.is_a?(Hash)
      return UNAVAILABLE unless foods.is_a?(Array) && foods.any?

      # Repeating an identical line can collapse into one row on save.
      seen = Set.new
      lines = foods.map do |food|
        return UNAVAILABLE unless food.is_a?(Hash)

        name, quantity, unit = food.values_at("name", "quantity", "unit")
        return UNAVAILABLE unless name.is_a?(String) && unit.is_a?(String) && quantity.is_a?(Numeric)
        return UNAVAILABLE unless seen.add?([ name.strip.downcase, quantity.to_f, unit.strip.downcase ])

        measure = RecipeIngredientMeasurement.resolve(name, quantity, unit, mass_grams_per_unit: nutrition.get_grams_for_unit(unit))
        return UNAVAILABLE unless measure

        measure.fetch("totals").symbolize_keys.merge(nutrition_available: true)
      end
      yield(slot.downcase, lines.sum { |line| line.fetch(:total_calories) }) if block_given?
      lines
    end
    nutrition.sum_nutrition(totals)
  end
end
