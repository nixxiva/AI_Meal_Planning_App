class MeasuredMealPlan
  RICE_PORTIONS_GRAMS = [ 220, 270, 320 ].freeze
  FISH_CHOICES = [ "raw boneless bangus fillet", "raw tilapia" ].freeze
  Option = Data.define(:meal, :calories, :foods)

  def self.select(target_kcal:, pantry_items:, policy:)
    new(policy).select(target_kcal: target_kcal, pantry_items: pantry_items)
  end

  def initialize(policy)
    @policy = policy
    @nutrition = NutritionService.new
    @validator = MealPlanValidator.new(policy)
  end

  def select(target_kcal:, pantry_items:)
    return unless @policy.supported?

    stock = stocked_foods(pantry_items)
    range = MealPlanEnergy.accepted_range(target_kcal)
    breakfast = RICE_PORTIONS_GRAMS.filter_map { |grams| option(egg_rice(grams)) }
    lunch = FISH_CHOICES.product(RICE_PORTIONS_GRAMS).filter_map { |fish, grams| option(grilled_fish(fish, grams)) }
    dinner = RICE_PORTIONS_GRAMS.filter_map { |grams| option(chicken_munggo(grams)) }

    days = breakfast.product(lunch, dinner).select { |day| range.cover?(day.sum(&:calories).to_d) }
    days.sort_by { |day| score(day, target_kcal, stock) }.each do |day|
      meals = day.map(&:meal)
      return meals if @validator.issues(meals).empty?
    end
    nil
  end

  private

  def option(meal)
    foods = meal.dig("recipe", "ingredients")
    return if foods.any? { |food| @policy.issue_for(food.fetch("name")) }

    lines = foods.map do |food|
      name, quantity, unit = food.values_at("name", "quantity", "unit")
      measure = measured_food(name, quantity, unit)
      return unless measure

      measure.fetch("totals").fetch("total_calories")
    end
    Option.new(meal: meal, calories: lines.sum, foods: foods.map { |food| reference(food.fetch("name")) })
  end

  def stocked_foods(pantry_items)
    pantry_items.filter_map do |item|
      name, quantity, unit = item.values_at(:name, :quantity, :unit)
      reference(name) if measured_food(name, quantity, unit)
    end
  end

  def reference(name)
    RecipeIngredientMeasurement::REFERENCES[RecipeIngredientMeasurement.lookup_key(name)]
  end

  def measured_food(name, quantity, unit)
    RecipeIngredientMeasurement.resolve(name, quantity, unit, mass_grams_per_unit: @nutrition.get_grams_for_unit(unit))
  end

  def score(day, target_kcal, stock)
    meal_target = target_kcal / 3.0
    calorie_difference = day.sum { |option| (option.calories - meal_target).abs }
    pantry_matches = (day.flat_map(&:foods) & stock).size
    [ calorie_difference, -pantry_matches ]
  end

  def make_meal(slot, title, foods)
    ingredients = foods.map do |name, quantity, unit|
      { "name" => name, "quantity" => quantity, "unit" => unit }
    end
    steps = yield(*foods.map { |name, amount, unit| portion_label(name, amount, unit) })
    { "meal_type" => slot, "recipe" => { "title" => title, "ingredients" => ingredients, "steps" => steps } }
  end

  def portion_label(name, amount, unit)
    return "#{amount} large raw #{amount == 1 ? 'egg' : 'eggs'}" if name == "large raw egg" && unit == "eggs"

    "#{amount} #{unit} #{name}"
  end

  def egg_rice(rice)
    make_meal("breakfast", "Egg fried rice with kamote",
      [ [ "cooked white rice", rice, "g" ], [ "large raw egg", 2, "eggs" ], [ "sweet potato", 180, "g" ],
        [ "canola oil", 10, "ml" ], [ "raw tomato", 50, "g" ] ]) do |staple, eggs, potato, oil, tomato|
      [ "Steam #{potato} until tender.", "Heat #{oil} over medium heat, then stir-fry #{staple}.",
        "Scramble #{eggs} until set, and fold into the rice.", "Serve with the kamote and #{tomato}." ]
    end
  end

  def grilled_fish(name, rice)
    tilapia = name == "raw tilapia"
    vegetable = tilapia ? "ampalaya" : "pechay"
    side = tilapia ? [ "sariwang gata", 50, "ml" ] : [ "sweet potato", 60, "g" ]
    make_meal("lunch", tilapia ? "Grilled tilapia with ginataang ampalaya" : "Grilled bangus with pechay and kamote",
      [ [ name, 200, "g" ], [ "cooked white rice", rice, "g" ], [ vegetable, 100, "g" ],
        [ "canola oil", 10, "ml" ], side ]) do |fish, staple, greens, oil, extra|
      finish = tilapia ? "Stir in #{extra} and simmer until the ampalaya is tender." : "Steam #{extra} until tender."
      [ "Grill #{fish} over medium heat until cooked through.",
        "Heat #{oil} over medium heat, then sauté #{greens}.", finish, "Serve over #{staple}." ]
    end
  end

  def chicken_munggo(rice)
    make_meal("dinner", "Chicken and munggo rice bowl",
      [ [ "raw boneless skinless chicken breast", 180, "g" ], [ "cooked white rice", rice, "g" ],
        [ "unsalted boiled mung beans", 140, "g" ], [ "okra", 100, "g" ], [ "canola oil", 10, "ml" ] ]) do |chicken, staple, beans, okra, oil|
      [ "Heat #{oil} over medium heat.", "Cook #{chicken} in the pan.",
        "Use a food thermometer to verify the chicken reaches an internal temperature of at least 74°C (165°F).",
        "Cook #{okra} until tender, then stir in #{beans} and warm through.", "Serve over #{staple}." ]
    end
  end
end
