require "bigdecimal"

class MealPlanPantryEstimate
  MEAL_ORDER = { "breakfast" => 0, "lunch" => 1, "dinner" => 2 }.freeze
  UNIT_ALIASES = {
    "piece" => %w[piece pieces pc pcs item items count unit units],
    "g" => %w[g gram grams],
    "kg" => %w[kg kilogram kilograms],
    "mg" => %w[mg milligram milligrams],
    "oz" => %w[oz ounce ounces],
    "lb" => %w[lb lbs pound pounds],
    "ml" => %w[ml milliliter milliliters],
    "l" => %w[l liter liters],
    "cup" => %w[cup cups],
    "tbsp" => %w[tbsp tablespoon tablespoons],
    "tsp" => %w[tsp teaspoon teaspoons]
  }.each_with_object({}) do |(unit, aliases), index|
    aliases.each { |entry| index[entry] = unit }
  end.freeze
  UNIT_SCALES = {
    "g" => [ "mass", 1 ], "kg" => [ "mass", 1000 ], "mg" => [ "mass", BigDecimal("0.001") ],
    "oz" => [ "imperial_mass", 1 ], "lb" => [ "imperial_mass", 16 ],
    "ml" => [ "volume", 1 ], "l" => [ "volume", 1000 ]
  }.freeze
  DECIMAL_AMOUNT = /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d{1,3})?\z/i
  Stock = Struct.new(:balances, :unknown_amount, :used_in, :uncertain_since)

  def initialize(pantry_items:)
    @pantry_items = pantry_items
  end

  def annotate!(meals)
    stock = stock_by_ingredient
    ordered_meals = meals.each_with_index.sort_by { |meal, index| [ MEAL_ORDER.fetch(meal["meal_type"], 3), index ] }

    ordered_meals.each do |meal, _index|
      meal_type = meal["meal_type"]
      next unless MEAL_ORDER.key?(meal_type)

      meal.fetch("recipe").fetch("recipe_ingredients").each do |row|
        name = ingredient_name(row.dig("ingredient", "ingredient_name"))
        row["pantry_preview"] = estimate(row, name, stock[name], meal_type)
      end
    end
    meals
  end

  private

  def stock_by_ingredient
    stock = Hash.new { |items, name| items[name] = Stock.new(Hash.new(0), false, [], []) }
    @pantry_items.each do |raw_name, raw_amount, raw_unit|
      name = ingredient_name(raw_name)
      amount = decimal_amount(raw_amount)
      next if name.empty? || amount&.zero?

      entry = stock[name]
      unit = canonical_unit(raw_unit, name)
      if amount && unit
        family, factor = unit_scale(unit)
        entry.balances[family] += amount * factor
      else
        entry.unknown_amount = true
      end
    end
    stock
  end

  def estimate(row, name, stock, meal_type)
    amount = decimal_amount(row["quantity"])
    unit = canonical_unit(row["unit"], name)
    uncertain = { "status" => "check_amount" }
    if stock.uncertain_since.any?
      return with_earlier_meals(uncertain, stock.uncertain_since, meal_type)
    end

    if name.empty? || !amount&.positive? || !unit
      stock.uncertain_since << meal_type if stock.unknown_amount || stock.balances.values.any?(&:positive?)
      return uncertain
    end

    family, factor = unit_scale(unit)
    required_amount = amount * factor
    available_amount = stock.balances[family]
    if available_amount >= required_amount
      stock.balances[family] -= required_amount
      stock.used_in << meal_type
      return { "status" => "covered" }
    end

    if stock.unknown_amount || stock.balances.any? { |kind, balance| kind != family && balance.positive? }
      stock.uncertain_since << meal_type
      return uncertain
    end

    result = with_earlier_meals({ "status" => "short",
      "missing_quantity" => ((required_amount - available_amount) / factor).to_s("F").sub(/\.0\z/, ""),
      "missing_unit" => unit }, stock.used_in, meal_type)
    stock.balances[family] = 0
    stock.used_in << meal_type if available_amount.positive?
    result
  end

  def with_earlier_meals(result, earlier_meals, meal_type)
    previous_meals = earlier_meals.uniq - [ meal_type ]
    result["earlier_meals"] = previous_meals if previous_meals.any?
    result
  end

  def ingredient_name(name)
    normalized = name.to_s.strip.downcase
    normalized == "eggs" ? "egg" : normalized
  end

  def canonical_unit(raw_unit, name)
    unit = raw_unit.to_s.strip.downcase
    return "piece" if name == "egg" && %w[egg eggs].include?(unit)

    UNIT_ALIASES[unit]
  end

  def unit_scale(unit)
    UNIT_SCALES.fetch(unit) { [ unit, 1 ] }
  end

  def decimal_amount(raw_amount)
    value = raw_amount.to_s.strip
    return unless value.bytesize <= 64 && DECIMAL_AMOUNT.match?(value)

    amount = BigDecimal(value, exception: false)
    amount if amount&.finite? && !amount.negative?
  end
end
