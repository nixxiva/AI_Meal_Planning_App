class RecipeIngredientMeasurement
  LOCAL_MASS_GRAMS = { "gramo" => 1, "kilo" => 1000 }.freeze

  UNIT_ALIASES = {
    "milliliter" => "ml", "milliliters" => "ml", "millilitre" => "ml", "millilitres" => "ml",
    "l" => "liter", "liters" => "liter", "litro" => "liter",
    "teaspoon" => "tsp", "teaspoons" => "tsp", "kutsarita" => "tsp",
    "tablespoon" => "tbsp", "tablespoons" => "tbsp", "kutsara" => "tbsp",
    "cups" => "cup", "tasa" => "cup", "eggs" => "egg", "itlog" => "egg",
    "cloves" => "clove", "butil" => "clove", "cans" => "can", "lata" => "can"
  }.freeze

  def self.lookup_key(name)
    name.downcase.tr(",()‐‑-", " ").squish
  end

  REFERENCES = YAML.safe_load_file(Rails.root.join("config/recipe_ingredient_measurements.yml")).each_with_object({}) do |food, index|
    food.fetch("names").each do |name|
      key = lookup_key(name)
      raise ArgumentError, "Duplicate ingredient alias: #{key}" if index.key?(key)

      index[key] = food
    end
  end.freeze

  def self.resolve(normalized_name, quantity, unit, mass_grams_per_unit:)
    reference = REFERENCES[lookup_key(normalized_name)]
    return unless reference

    unit_name = unit.to_s.strip.downcase
    portion = UNIT_ALIASES.fetch(unit_name, unit_name)
    grams_per_unit = mass_grams_per_unit || LOCAL_MASS_GRAMS[unit_name] || reference.dig("portions", portion)
    amount = Float(quantity, exception: false)
    return unless grams_per_unit && amount&.finite? && amount.positive?

    grams = amount * grams_per_unit
    return unless grams.finite? && grams.positive?

    scale = grams / reference.fetch("reference_grams", 100)
    totals = reference.fetch("totals").transform_values { |value| value * scale }
    return unless totals.values.all?(&:finite?)

    { "grams" => grams, "source" => reference.fetch("source"), "totals" => totals }
  end
end
