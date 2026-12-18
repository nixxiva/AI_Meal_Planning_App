class MealFoodPolicy
  class UnsupportedProfile < ArgumentError; end
  ALLERGY_ERROR = "An allergy is not supported. Review Allergies in Settings. Keep all real allergies listed."
  DIET_ERROR = "A dietary preference is not supported. Review Dietary preferences in Settings. Leave it blank if you have none."

  # A nutrition reference alone does not establish compatibility. New records,
  # blends and unreviewed foods stay unknown when a hard restriction is active.
  PLAIN_FDC_IDS = %w[
    169757 169756 169251 171413 168917 168483 169230 170000 790577 169231 170457
    169301 170390 169222 170402 168393 168391 168416 169228 169260 169975 169979
    170393 168409 168482 169308 174256 174257 169957 172336 172237 173468 170931
    169655 168833 169910 169926 173944 169302 170391 169223 170403 168394 168417
    173647 171320 168451 167763 170917 2343892 2344845
  ].freeze
  FOOD_GROUPS = {
    fish: %w[173675 171995 175176 175177 174531],
    meat: %w[171477 167812 173627 172385 171077], egg: %w[171287 173424],
    milk: %w[2340764], coconut: %w[170172 171412 170169],
    soy: %w[174277 2342917], wheat: %w[174277 2342917], gluten: %w[173904]
  }.freeze
  TERMS = {
    fish: %w[fish isda bangus milkfish tilapia tuna salmon sardines anchovy anchovies patis bagoong],
    shellfish: %w[shellfish shrimp shrimps prawns prawn crab crabs lobster mussels oyster oysters squid hipon alimango tahong pusit bagoong],
    meat: %w[pork baboy liempo chicken manok beef baka meat bacon ham lamb duck sausage lard gelatin],
    egg: %w[egg eggs itlog mayonnaise mayo], milk: %w[milk dairy gatas butter cheese keso whey yogurt cream],
    peanut: %w[peanut peanuts groundnut groundnuts mani],
    tree_nut: %w[nut nuts almond almonds cashew cashews kasoy walnut walnuts hazelnut hazelnuts pistachio pistachios pecan pecans],
    coconut: %w[coconut gata niyog], soy: %w[soy soya soybean soybeans tofu tokwa toyo shoyu],
    wheat: %w[wheat trigo flour bread shoyu toyo] + [ "soy sauce" ],
    gluten: %w[gluten rye barley oats oat], honey: %w[honey]
  }.freeze
  ALLERGIES = {
    "fish" => %i[fish], "shellfish" => %i[shellfish], "seafood" => %i[fish shellfish],
    "egg" => %i[egg], "eggs" => %i[egg], "dairy" => %i[milk], "milk" => %i[milk],
    "peanut" => %i[peanut], "peanuts" => %i[peanut], "tree nuts" => %i[tree_nut coconut],
    "nuts" => %i[peanut tree_nut coconut], "soy" => %i[soy], "wheat" => %i[wheat],
    "gluten" => %i[wheat gluten], "tofu" => %i[soy]
  }.freeze
  DIETS = {
    "vegetarian" => %i[meat fish shellfish], "vegan" => %i[meat fish shellfish egg milk honey],
    "gluten free" => %i[wheat gluten], "dairy free" => %i[milk],
    "high protein" => [], "filipino cuisine" => []
  }.freeze

  # Only alternate names for the same choice share a checkbox. For example,
  # tofu and soy have the same conservative rule but are distinct declarations.
  ALIASES = { "egg" => [ "eggs" ], "milk" => [ "dairy" ], "peanut" => [ "peanuts" ] }.freeze
  LABELS = { "egg" => "Eggs", "milk" => "Milk / Dairy", "peanut" => "Peanuts",
    "gluten free" => "Gluten-free", "dairy free" => "Dairy-free" }.freeze
  DESCRIPTIONS = {
    "seafood" => "Includes fish and shellfish.",
    "tree nuts" => "This filter also excludes coconut.",
    "nuts" => "Excludes peanuts, tree nuts and coconut.",
    "gluten" => "This filter also excludes wheat and oats.",
    "tofu" => "This filter excludes soy.",
    "vegan" => "Includes vegetarian exclusions plus eggs, milk and honey.",
    "high protein" => "A preference only. No protein target is guaranteed."
  }.freeze

  def self.options
    restrictions, preferences = DIETS.keys.partition { |name| DIETS.fetch(name).any? }
    {
      dietary_restrictions: restrictions, preferences: preferences,
      allergies: ALLERGIES.keys - ALIASES.values.flatten
    }.transform_values do |names|
      names.map do |name|
        { value: name, label: LABELS.fetch(name, name.capitalize),
          aliases: ALIASES.fetch(name, []), description: DESCRIPTIONS.fetch(name, "") }
      end
    end
  end

  def self.no_diet?(name)
    name.to_s.strip.casecmp?("none")
  end

  def self.diet_rule(name)
    return [] if no_diet?(name)

    DIETS[RecipeIngredientMeasurement.lookup_key(name.to_s)]
  end

  def self.allergy_rule(name)
    ALLERGIES[RecipeIngredientMeasurement.lookup_key(name.to_s)]
  end

  def initialize(preferences)
    allergies = Array(preferences[:allergies]).map { |name| self.class.allergy_rule(name) }
    diets = Array(preferences[:dietary_preferences]).map { |name| self.class.diet_rule(name) }
    @errors = []
    @errors << ALLERGY_ERROR if allergies.include?(nil)
    @errors << DIET_ERROR if diets.include?(nil)
    @groups = (allergies + diets).compact.flatten.uniq
    @forbidden = word_pattern(@groups.flat_map { |group| TERMS.fetch(group) })
    dislikes = keys(preferences[:disliked_ingredients]).flat_map do |key|
      food = RecipeIngredientMeasurement::REFERENCES[key]
      food ? keys(food.fetch("names")) : [ key ]
    end.uniq
    @disliked_words = word_pattern(dislikes)
  end

  def supported?
    @errors.empty?
  end

  def check_profile!
    raise UnsupportedProfile, @errors.join(" ") unless supported?
  end

  def issue_for(name)
    key = RecipeIngredientMeasurement.lookup_key(name)
    if @groups.any?
      id = RecipeIngredientMeasurement::REFERENCES.dig(key, "source")&.[](/ FDC (\d+)\z/, 1)
      groups = FOOD_GROUPS.filter_map { |group, ids| group if ids.include?(id) }
      groups << :soy if %w[tofu tokwa].include?(key)
      return "restricted_food" if groups.intersect?(@groups) || forbidden_word?(key)
      return "unverified_food" if groups.empty? && !PLAIN_FDC_IDS.include?(id)
    end
    "disliked_food" if @disliked_words.match?(key)
  end

  def issue_for_text(text)
    key = RecipeIngredientMeasurement.lookup_key(text)
    return "restricted_food" if forbidden_word?(key)
    "disliked_food" if @disliked_words.match?(key)
  end

  private

  def keys(values)
    Array(values).map { |value| RecipeIngredientMeasurement.lookup_key(value) }.reject(&:blank?)
  end

  def word_pattern(terms)
    /\b#{Regexp.union(terms)}\b/
  end

  def forbidden_word?(key)
    @forbidden.match?(key.gsub(/\bcoconut milk\b/, "coconut").gsub(/\bitlog ng manok\b/, "itlog"))
  end
end
