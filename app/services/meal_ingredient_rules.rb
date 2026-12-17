class MealIngredientRules
  PREFERRED_FOODS = [
    "cooked white rice", "dry mung beans", "unsalted boiled mung beans", "large raw egg",
    "raw boneless skinless chicken thigh", "raw boneless skinless chicken breast", "roasted boneless skinless chicken breast",
    "raw boneless bangus fillet", "grilled bangus", "raw tilapia", "grilled tilapia",
    "pechay", "okra", "ampalaya", "raw tomato", "sweet potato", "bawang", "sariwang gata",
    "canola oil", "olive oil", "table salt", "water"
  ].freeze

  PORTION_EXAMPLES = [
    [ "cooked white rice", 150, "g" ], [ "unsalted boiled mung beans", 150, "g" ],
    [ "large raw egg", 1, "egg" ], [ "raw boneless bangus fillet", 150, "g" ], [ "raw tilapia", 150, "g" ],
    [ "raw boneless skinless chicken breast", 150, "g" ], [ "canola oil", 5, "ml" ], [ "sariwang gata", 50, "ml" ]
  ].freeze

  def self.available?(name, policy)
    RecipeIngredientMeasurement::REFERENCES.key?(RecipeIngredientMeasurement.lookup_key(name)) && !policy.issue_for(name)
  end

  # These are choices for a new recipe, never conversions of the user's stock.
  BANGUS_NAMES = [ "bangus", "milkfish", "bangus fillet", "boneless bangus", "milkfish fillet" ].freeze
  CHOICES = {
    [ "oil", "oils", "mantika", "langis", "cooking oil", "mantikang panluto" ] =>
      "Name the oil, e.g. canola oil in ml or olive oil in tsp.",
    BANGUS_NAMES =>
      "Weigh raw boneless bangus fillet before cooking or grilled bangus after cooking in g.",
    [ "rice", "kanin", "bigas", "white rice", "malamig na kanin" ] =>
      "Give rice type and state, e.g. cooked white rice in g for fried rice or a ready-to-serve bowl.",
    [ "munggo", "monggo", "mungo", "mongo", "mung bean", "mung beans" ] =>
      "Distinguish dry mung beans from unsalted boiled mung beans in g.",
    [ "chicken", "chicken breast", "chicken breasts", "chicken thigh", "chicken thighs", "manok",
      "dibdib ng manok", "hita ng manok" ] =>
      "Specify state, cut, skin and bone, e.g. roasted boneless skinless chicken breast in g.",
    [ "egg", "eggs", "large egg", "large eggs", "raw egg", "raw eggs", "itlog", "itlog ng manok" ] =>
      "Specify size and state, e.g. large raw egg or large hard boiled egg with unit egg."
  }.freeze
  MIXTURES = [ "mixed vegetables", "mixed veggies", "halo halong gulay", "halong gulay" ].freeze
  MIXTURE_HINT = "List mixed vegetables as separate measured foods, e.g. carrot and sitaw each in g."
  VAGUE_UNITS = [ "pinch", "pinches", "kurot", "handful", "handfuls", "to taste" ].freeze
  UNIT_HINT = "Choose measurable amounts, e.g. table salt in g. Never convert a pinch by guessing."
  RICE_HINT = "For bowls or fried rice, list cooked white rice in grams as served. For raw rice, specify grain and enrichment only if known, then boil, simmer or steam the rice before serving or frying."
  RICE_MATCH_HINT = "Use one cooked white rice entry in grams as served. Remove raw rice and its boiling step. Never assume raw and cooked portions have the same weight."
  FISH_HINT = "For raw bangus or tilapia, name the fish in the cooking step and cook until cooked through. Timing or browning alone is insufficient."
  CHICKEN_HINT = "For raw chicken, first cook the chicken. Next use a food thermometer to verify the chicken reaches an internal temperature of at least 74°C (165°F). Only then serve."
  OIL_HINT = "Use only the listed amount of oil. Divide it into measured portions if needed. Remove instructions to add unmeasured extra oil."

  def self.guidance(policy = MealFoodPolicy.new({}), with_calories: false)
    foods = PREFERRED_FOODS.select { |name| available?(name, policy) }
    choices = if with_calories
      kcal = foods.index_with do |name|
        measure = RecipeIngredientMeasurement.resolve(name, 100, "g", mass_grams_per_unit: 1)
        measure.dig("totals", "total_calories").round(2)
      end
      portions = measured_portions(foods)
      [
        "Preferred foods (kcal per 100 g): #{kcal.to_json}",
        ("Measured portions (kcal): #{portions.to_json}" if portions.any?)
      ].compact.join("\n")
    else
      "Preferred foods: #{foods.to_json}"
    end
    examples = [ *CHOICES.values, MIXTURE_HINT, UNIT_HINT, RICE_HINT, FISH_HINT, CHICKEN_HINT, OIL_HINT ].reject { |text| policy.issue_for_text(text) }
    [
      "Use these exact names when they fit. Match each step to the listed preparation and weight.",
      choices,
      *examples
    ].join("\n")
  end

  def self.measured_portions(foods)
    PORTION_EXAMPLES.each_with_object({}) do |(name, amount, unit), portions|
      next unless foods.include?(name)

      measure = RecipeIngredientMeasurement.resolve(name, amount, unit, mass_grams_per_unit: unit == "g" ? 1 : nil)
      next unless measure

      label = unit == "egg" ? "#{amount} #{name}" : "#{amount} #{unit} #{name}"
      portions[label] = measure.dig("totals", "total_calories").round(2)
    end
  end
  private_class_method :measured_portions

  # A preparation label does not establish a nutrient profile or a compatible diet.
  def self.preparation_for(name)
    key = RecipeIngredientMeasurement.lookup_key(name)
    case key
    when /\A(?:raw|uncooked)\b.*\bchicken\b/, /\Achicken\b.*\braw\z/, /\Ahilaw na manok\b/
      "raw_chicken"
    when /\A(?:(?:raw|uncooked|dry) (?:long grain )?(?:white )?rice|(?:white )?rice (?:raw|uncooked|dry))\z/
      "raw_rice"
    when /\A(?:(?:cooked|steamed) rice|rice (?:cooked|steamed))\z/
      "cooked_rice"
    else
      RecipeIngredientMeasurement::REFERENCES.dig(key, "preparation")
    end
  end

  def self.issue_for(name, unit)
    key = RecipeIngredientMeasurement.lookup_key(name)
    return { code: "mixed_ingredients", hint: MIXTURE_HINT } if MIXTURES.include?(key)

    choice = CHOICES.find { |names, _| names.include?(key) }
    return { code: "ambiguous_ingredient", hint: choice.last } if choice
    return { code: "imprecise_unit", hint: UNIT_HINT } if VAGUE_UNITS.include?(RecipeIngredientMeasurement.lookup_key(unit))

    nil
  end

  def self.correction(name, steps, policy, fallback)
    key = RecipeIngredientMeasurement.lookup_key(name)
    if BANGUS_NAMES.include?(key)
      if steps.any? { |step| step.match?(/\bgrilled (?:bangus|milkfish)\b/i) } && steps.none? { |step| step.match?(/\bgrill\b/i) }
        return "List grilled bangus in grams after cooking and serve that cooked portion." if available?("grilled bangus", policy)
      elsif available?("raw boneless bangus fillet", policy)
        return "List raw boneless bangus fillet in grams before cooking. Cook the bangus until cooked through before serving."
      end
    end
    return "Remove this ingredient and its steps." if policy.issue_for_text(fallback)

    fallback
  end
end
