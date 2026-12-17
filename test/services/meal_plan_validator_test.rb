require "test_helper"

class MealPlanValidatorTest < ActiveSupport::TestCase
  self.fixture_table_names = []
  RAW_RICE = "raw unenriched long grain white rice"

  test "P34 unmeasured extra canola oil is corrected in both affected recipes" do
    meals = JSON.parse(file_fixture("filipino_p34.json").read).fetch(1)
    validator = MealPlanValidator.new(MealFoodPolicy.new({}))
    errors = validator.issues(meals)
    assert_equal [ "breakfast.recipe.steps[4]", "dinner.recipe.steps[3]" ], errors.pluck(:path)
    assert_equal [ "unmeasured_oil" ], errors.pluck(:code).uniq
    assert_includes MealIngredientRules.guidance, errors.first[:hint]
    meals.each do |meal|
      meal.dig("recipe", "steps").each { |step| step.sub!(", then add a little more canola oil if necessary", "") }
    end
    assert_empty validator.issues(meals)
  end

  test "oil checks allow measured portions, negation and non-oil additions" do
    [ "Add more oil.", "Drizzle extra olive oil as needed.", "Add a splash of oil." ].each do |step|
      assert_equal [ "unmeasured_oil" ], issues("olive oil", step).pluck(:code), step
    end
    assert_empty issues("canola oil", "Heat 5 ml of oil.", "Add the remaining 5 ml of oil.")
    assert_empty issues("olive oil", "Do not add more oil.", "Never add extra oil.", "Add more tomatoes.")
    assert_empty issues("olive oil", "Add more garlic to the oil.")
  end

  test "P34 chicken needs an internal thermometer check before serving" do
    meals = JSON.parse(file_fixture("filipino_p34.json").read).fetch(2)
    policy = MealFoodPolicy.new(allergies: [ "peanuts" ])
    validator = MealPlanValidator.new(policy)
    error = validator.issues(meals).sole
    assert_equal "chicken_doneness", error[:code]
    assert_equal "dinner.recipe.steps", error[:path]
    assert_includes error[:hint], "74°C"
    assert_includes MealIngredientRules.guidance(policy), error[:hint]
    refute_includes MealIngredientRules.guidance(MealFoodPolicy.new(dietary_preferences: [ "vegan" ])), "chicken"
    vegan = MealPlanValidator.new(MealFoodPolicy.new(dietary_preferences: [ "vegan" ]))
    refute_includes vegan.issues(meals).pluck(:code), "chicken_doneness"
    meals.last.dig("recipe", "steps") << "Use a food thermometer to verify the chicken reaches an internal temperature of at least 74°C before serving."
    assert_empty validator.issues(meals)
  end

  test "the thermometer check must precede serving" do
    thigh = "raw boneless skinless chicken thigh"
    check = "Use a thermometer to verify chicken reaches 74°C internally."
    assert_equal [ "chicken_doneness" ], issues(thigh, "Cook chicken.", "Serve the chicken.", check).pluck(:code)
    assert_equal [ "chicken_doneness" ], issues(thigh, "Cook chicken. Serve chicken. #{check}").pluck(:code)
    assert_empty issues(thigh, "Cook chicken.", check, "Serve the chicken.")
  end

  test "P45 a thermometer reminder before the chicken cooks cannot verify doneness" do
    breast = "raw boneless skinless chicken breast"
    check = "Use a food thermometer to verify the chicken reaches an internal temperature of at least 74°C (165°F) after cooking."
    cook = "Add the chopped chicken and cook until browned."
    prep = "Chop the raw boneless skinless chicken breast into pieces."
    assert_equal [ "chicken_doneness" ], issues(breast, prep, check, "Heat oil.", cook).pluck(:code)
    assert_equal [ "chicken_doneness" ], issues(breast, "#{check} #{cook}").pluck(:code)
    assert_empty issues(breast, prep, cook, check)
    assert_empty issues(breast, "Add 150 g of raw boneless skinless chicken breast to the pan and cook until browned.", check)
    assert_empty issues(breast, "#{cook} #{check} Serve immediately.")
  end

  test "only cooking the chicken qualifies before a thermometer check" do
    check = "Use a thermometer to check chicken reaches 74°C internally."
    [ "Slice the chicken.", "Cook rice and chop the chicken.", "Do not cook the chicken.", "Add chicken and cook the rice." ].each do |step|
      assert_equal [ "chicken_doneness" ], issues("raw boneless skinless chicken thigh", step, check).pluck(:code), step
    end
  end

  test "raw thigh requires a chicken-specific temperature, method and unit" do
    thigh = "raw boneless skinless chicken thigh"
    [
      "Brown the chicken for five minutes.",
      "Use a thermometer to check that the chicken reaches 73°C internally.",
      "Check the chicken reaches an internal temperature of 165°F.",
      "Roast chicken at 180°C. Use a thermometer to check the sauce reaches 74°C internally.",
      "Use a thermometer to check that chicken reaches 74°F internally."
    ].each do |step|
      assert_equal [ "chicken_doneness" ], issues(thigh, "Roast chicken.", step).pluck(:code), step
    end
    assert_empty issues(thigh, "Cook chicken until its internal temperature reaches 165°F on a food thermometer.")
    assert_empty issues(thigh, "Grill the chicken.", "Use a thermometer to confirm the internal temperature of the chicken is at least 74°C.")
    assert_empty issues("roasted skinless chicken breast", "Slice the chicken.")
    assert_empty issues("hilaw na itlog ng manok", "Scramble the egg until fully cooked.")
  end

  test "a raw and cooked rice pair is ambiguous even without the words raw rice in the steps" do
    errors = issues("raw white rice", "Boil the rice.", "Serve 150 g cooked white rice.", extra: [ "cooked white rice" ])
    assert_equal [ "rice_preparation" ], errors.pluck(:code)
    assert_empty issues("raw white rice", "Boil the rice.", "Serve cooked rice.", extra: [ "rice vinegar" ])
  end

  test "preparation checks distinguish missing vegetables from aliases and negative instructions" do
    assert_equal [ "unlisted_ingredient" ], issues("ampalaya", "Chop the ampalaya and slice the okra.").pluck(:code)
    assert_empty issues("hilaw na okra", "Slice the okra.")
    assert_empty issues("bok choy", "Chop the pechay.")
    assert_empty issues("water", "Do not add okra.")
    assert_empty issues("water", "Skip the okra.")
  end

  test "corrections cannot recommend a disliked alternative" do
    errors = issues("bangus", "Serve grilled bangus.", dislikes: [ "grilled bangus" ])
    refute_includes errors.pluck(:hint).join, "grilled bangus"
    rice = issues("raw white rice", "Serve cooked rice.", dislikes: [ "cooked white rice" ])
    refute_includes rice.pluck(:hint).join, "Use one cooked white rice"
  end

  test "rice preparation applies independently of exact nutrition and allergy matches" do
    [ "raw white rice", "uncooked white rice", "white rice (raw)", "dry white rice", "raw long-grain white rice" ].each do |name|
      assert_equal [ "rice_preparation" ], issues(name, "Serve over 150g of cooked white rice.").pluck(:code), name
      assert_equal [ "rice_preparation" ], issues(name, "Boil the rice.", "Serve 100g of cooked white rice.").pluck(:code), name
      assert_empty issues(name, "Boil the rice until tender.", "Stir-fry the cooled rice.")
      assert_nil RecipeIngredientMeasurement.resolve(name, 100, "g", mass_grams_per_unit: 1)
      errors = issues(name, "Serve over cooked rice.", allergies: [ "peanuts" ])
      assert_equal %w[rice_preparation unverified_food], errors.pluck(:code).sort
    end
    assert_empty issues("raw white rice flour", "Mix into the batter.")
    assert_empty issues("raw rice vinegar", "Drizzle over the salad.")
    assert_empty issues("cooked white rice", "Use raw rice flour to thicken the sauce.")
  end

  test "rice correction identifies a missing cooking step separately from repeated weights" do
    missing = issues("uncooked white rice", "Serve over 150g of cooked white rice.", allergies: [ "peanuts" ])
    hints = missing.index_by { |issue| issue[:code] }
    assert_includes hints.fetch("rice_preparation").fetch(:hint), "cooked white rice"
    assert_includes hints.fetch("unverified_food").fetch(:hint), "cooked white rice"
    repeated = issues(RAW_RICE, "Boil the rice.", "Serve 100g of cooked white rice.").sole
    assert_includes repeated.fetch(:hint), "same weight"
  end

  test "boiling another food does not prepare the rice" do
    errors = issues(RAW_RICE, "Boil the mung beans until tender.", "Serve over 100 g of cooked white rice.")
    assert_equal [ "rice_preparation" ], errors.pluck(:code)
    assert_equal "lunch.recipe.steps", errors.sole.fetch(:path)
    assert_empty issues(RAW_RICE, "Boil the rice in water until tender.", "Serve the cooked rice.")
    assert_empty issues("cooked white rice", "Stir-fry the rice.")
    assert_empty issues("rice vinegar", "Add to the salad.")
  end

  test "cooking rice after serving it does not satisfy the required order" do
    assert_equal [ "rice_preparation" ], issues("uncooked unenriched long grain white rice",
      "Serve over cooked rice.", "Boil the rice in water.").pluck(:code)
  end

  test "changing only the ingredient or repeating the raw weight as cooked is not a correction" do
    assert_equal [ "rice_preparation" ], issues("cooked white rice", "Add 100 g of raw unenriched long grain white rice and stir-fry.").pluck(:code)
    assert_equal [ "rice_preparation" ], issues(RAW_RICE, "Boil the rice.", "Serve 100g of cooked white rice.").pluck(:code)
    assert_empty issues(RAW_RICE, "Boil 100 g of raw rice in water.", "Serve the cooked rice.")
  end

  test "a mixed instruction cannot give the egg or beans credit for cooking a different food" do
    assert_equal [ "fish_doneness" ], issues("raw tilapia", "Cook the egg until cooked through, then add tilapia for one minute.").pluck(:code)
    assert_equal [ "rice_preparation" ], issues(RAW_RICE, "Boil the beans and serve over cooked white rice.").pluck(:code)
  end

  test "the doneness cue must refer to the raw fish" do
    errors = issues("hilaw na bangus", "Scramble the egg until cooked through.", "Add bangus and fry for one minute.")
    assert_equal [ "fish_doneness" ], errors.pluck(:code)
    assert_equal [ "fish_doneness" ], issues("raw tilapia", "Fry tilapia until browned.", "Add egg and cook until the egg is cooked through.").pluck(:code)
    assert_empty issues("raw tilapia", "Grill tilapia until cooked through.")
    assert_empty issues("raw milkfish", "Add the bangus.", "Simmer until opaque.")
    assert_empty issues("grilled bangus", "Reheat the bangus for one minute.")
  end

  test "P58 recipes cannot count the same mung beans as dry and boiled" do
    recorded = JSON.parse(file_fixture("filipino_p58_munggo.json").read)
    validator = MealPlanValidator.new(MealFoodPolicy.new({}))
    recorded.zip([ "dinner.recipe.steps[0]", "lunch.recipe.steps[2]" ]).each do |meal, path|
      day = %w[breakfast lunch dinner].map do |slot|
        if slot == meal.fetch("meal_type")
          meal
        else
          { "meal_type" => slot, "recipe" => { "title" => slot, "steps" => [ "Serve the cooked rice." ],
            "ingredients" => [ { "name" => "cooked white rice", "quantity" => 100, "unit" => "g" } ] } }
        end
      end
      issue = validator.issues(day).find { |error| error[:code] == "mung_bean_preparation" }
      assert issue, path
      assert_equal path, issue.fetch(:path)
      assert_includes issue.fetch(:hint), "one"
    end
  end

  test "mung bean aliases resolve to the same dry and boiled references" do
    step = "Boil 100 g of Dry Mung Beans until tender, then set aside as Unsalted Boiled Mung Beans."
    assert_equal [ "mung_bean_preparation" ], issues("tuyong munggo", step, extra: [ "nilagang munggo na walang asin" ]).pluck(:code)
  end

  test "single measured mung bean lines and expressly separate batches pass" do
    cook = "Boil 100 g of dry mung beans until tender, then set aside as unsalted boiled mung beans."
    dry = "dry mung beans"
    boiled = "unsalted boiled mung beans"
    assert_empty issues(dry, cook)
    assert_empty issues(boiled, "Warm the measured boiled mung beans and serve.")
    assert_empty issues(dry, "Boil the dry mung beans until tender.",
      "Serve with 100 g of unsalted boiled mung beans from a separate batch.", extra: [ boiled ])
    assert_empty issues(dry, cook,
      "Add 100 g of unsalted boiled mung beans from a separate batch.", extra: [ boiled ])
    assert_empty issues(dry,
      "Boil the dry mung beans until tender, then add a second, previously boiled batch and serve as unsalted boiled mung beans.",
      extra: [ boiled ])
    assert_empty issues(dry, "Do not boil dry mung beans and serve as unsalted boiled mung beans.",
      "Weigh each batch separately.", extra: [ boiled ])
  end

  private

  def issues(name, *steps, allergies: [], extra: [], dislikes: [])
    meals = %w[breakfast lunch dinner].map do |slot|
      food = { "name" => slot == "lunch" ? name : "water", "quantity" => 100, "unit" => "g" }
      recipe = { "title" => slot, "ingredients" => [ food ], "steps" => slot == "lunch" ? steps : [ "Serve." ] }
      extra.each { |other| recipe["ingredients"] << food.merge("name" => other) } if slot == "lunch"
      { "meal_type" => slot, "recipe" => recipe }
    end
    MealPlanValidator.new(MealFoodPolicy.new(allergies: allergies, disliked_ingredients: dislikes)).issues(meals)
  end
end
