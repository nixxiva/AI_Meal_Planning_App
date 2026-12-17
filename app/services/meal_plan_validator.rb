class MealPlanValidator
  NUMBERED_STEP_PREFIX = /\A[[:blank:]]*(?:step[[:blank:]]+[0-9]+\b|[0-9]+[.):](?![0-9]))/i
  POLICY_HINTS = {
    "restricted_food" => "Remove the restricted food, including in steps.",
    "unverified_food" => "Use a simple verified food compatible with all restrictions.",
    "disliked_food" => "Omit the disliked food."
  }.freeze

  def initialize(policy)
    @policy = policy
  end

  def issues(meals)
    unless complete_day?(meals)
      return [ { path: "day", code: "invalid_meals", hint: "Provide breakfast, lunch and dinner exactly once." } ]
    end

    meals.flat_map do |meal|
      recipe = meal["recipe"]
      path = "#{meal["meal_type"].downcase}.recipe"
      next [ { path: path, code: "missing_recipe" } ] unless recipe.is_a?(Hash)

      errors = []
      errors << text_issue(recipe["title"], "#{path}.title")
      steps = recipe["steps"]
      if steps.is_a?(Array) && steps.any?
        steps.each_with_index { |step, i| errors << text_issue(step, "#{path}.steps[#{i}]", step: true) }
      else
        errors << { path: "#{path}.steps", code: "missing_steps" }
      end
      foods = recipe["ingredients"]
      if foods.is_a?(Array) && foods.any?
        instructions = Array(steps).grep(String)
        foods.each_with_index { |food, i| errors << ingredient_issue(food, "#{path}.ingredients[#{i}]", instructions) }
      else
        errors << { path: "#{path}.ingredients", code: "missing_ingredients" }
      end
      if foods.is_a?(Array) && steps.is_a?(Array) && steps.any? && steps.all? { |step| single_line?(step) }
        errors.concat(preparation_issues(foods, steps, path))
      end
      errors.compact
    end.first(12)
  end

  private

  RAW_FISH = {
    "raw_bangus" => /\b(?:bangus|milkfish)\b/i,
    "raw_tilapia" => /\btilapia\b/i
  }.freeze
  FISH_CUE = /\b(?:cooked through|fully cooked|opaque|flakes? easily|lutong[- ]luto)\b/i
  CHICKEN_COOKING = /
    \b(cook|grill|roast|bake|boil|poach|simmer|steam|stir[- ]fry|fry|saut[ée]|sear|add)\s+
    (?:\d+(?:\.\d+)?\s*(?:g|grams?|kg)\s+(?:of\s+)?)?
    (?:(?:the|raw|boneless|skinless|chopped|sliced|diced|marinated|seasoned|cubed)\s+)*
    (?:chicken|manok)\b(?!\s+(?:stock|broth|fat|seasoning)\b)
  /ix
  CHICKEN_TEMPERATURE = /
    \b(?:chicken|manok)(?:'s)?\s+(?:until\s+)?(?:its\s+)?
    (?:(?:is|reaches?)\s+)?(?:an?\s+)?(?:internal\s+temperature\s+(?:of|is|reaches?)\s+)?
    (?:at\s+least\s+)?(\d+(?:\.\d+)?)\s*°?\s*([CF])\b
  /ix
  RAW_RICE = /\b(?:raw|uncooked|dry) (?:(?:unenriched|long[- ]grain|white) )*rice\b(?! (?:flour|vinegar|noodles))/i
  COOKED_WEIGHT = /\b(\d+(?:\.\d+)?)\s*(?:g|grams?|gramo)\s+(?:of )?(?:cooked|steamed) (?:white )?rice\b/i
  COOK_RICE = /
    \b(?:boil|steam|simmer|cook|saingin)\s+(?:(?:the|your)\s+)?
    (?:\d+(?:\.\d+)?\s*(?:g|grams?|cups?)\s+(?:of\s+)?)?
    (?:(?:raw|dry|uncooked|unenriched|long[-\s]grain|white)\s+)*(?:rice|bigas)\b
  /ix
  DRY_MUNG_BEANS = RecipeIngredientMeasurement::REFERENCES.fetch("dry mung beans")
  BOILED_MUNG_BEANS = RecipeIngredientMeasurement::REFERENCES.fetch("unsalted boiled mung beans")
  DRY_MUNG_BEAN_NAME = Regexp.new(Regexp.union(DRY_MUNG_BEANS.fetch("names")).source, Regexp::IGNORECASE)
  BOILED_MUNG_BEAN_NAME = Regexp.new(Regexp.union(BOILED_MUNG_BEANS.fetch("names")).source, Regexp::IGNORECASE)
  MUNG_BEAN_AMOUNT = /\d+(?:\.\d+)?\s*(?:g|grams?|kg|cups?)\s+(?:of\s+)?/
  MUNG_BEAN_BATCH_LINK = /
    \A\s*(?:boil|cook|simmer)\s+(?:the\s+)?(?:#{MUNG_BEAN_AMOUNT})?
    #{DRY_MUNG_BEAN_NAME}\b
    (?:\s+until\s+[^,.!?;]+?)?\s*,?\s+(?:then|and)\s+
    (?:set\s+(?:them\s+)?aside|serve(?:\s+them)?)\s+as\s+(?:the\s+)?(?:#{MUNG_BEAN_AMOUNT})?
    #{BOILED_MUNG_BEAN_NAME}\b
  /ix
  SEPARATE_MUNG_BEAN_BATCH = /
    \A\s*(?:add|use|serve\s+with|stir\s+in)\s+(?:(?:an?\s+)?additional\s+)?
    (?:#{MUNG_BEAN_AMOUNT})?#{BOILED_MUNG_BEAN_NAME}
    \s+from\s+(?:a\s+separate|another)\s+batch\b
  /ix

  # Only explicit preparation commands for known vegetables. A passing check
  # does not imply that every food in free text was recognized.
  VEGETABLE_ACTION = /(?:\A|[.,;]\s*|\band\s+)(?:slice|chop|cut|add|stir in)\s+(?:the\s+)?(?:raw\s+)?(okra|pechay|ampalaya)\b(?!\s+baguio)/i
  UNMEASURED_OIL = /
    (?:\A|[.,;]\s*|\b(?:then|and|optionally)\s+)(?:add|pour|drizzle|use|heat)\s+
    (?:(?:a\s+little\s+)?(?:more|extra|additional)|a\s+(?:splash|drizzle|bit)\s+of)\s+
    (?:(?:olive|canola|cooking|vegetable|coconut|sesame|sunflower)\s+)?oil\b
  /ix

  def preparation_issues(foods, steps, path)
    valid = foods.select { |food| food.is_a?(Hash) && single_line?(food["name"]) && single_line?(food["unit"]) }
    states = valid.group_by { |food| MealIngredientRules.preparation_for(food["name"]) }
    errors = []
    if (states.key?("raw_rice") && states.key?("cooked_rice")) ||
        states.fetch("raw_rice", []).any? { |food| repeats_raw_weight?(food, steps) || !rice_cooked_first?(steps) } ||
        (states.key?("cooked_rice") && steps.any? { |step| step.match?(RAW_RICE) })
      errors << { path: "#{path}.steps", code: "rice_preparation", hint: rice_correction }
    end

    RAW_FISH.each do |state, fish|
      next unless states.key?(state) && !fish_cue?(steps, fish)
      next if states[state].any? { |food| @policy.issue_for(food["name"]) }

      errors << { path: "#{path}.steps", code: "fish_doneness", hint: "Name the listed raw fish and cook it until cooked through before serving." }
    end

    if states.fetch("raw_chicken", []).any? { |food| !@policy.issue_for(food["name"]) } && !chicken_temperature_check?(steps)
      errors << { path: "#{path}.steps", code: "chicken_doneness", hint: MealIngredientRules::CHICKEN_HINT }
    end

    references = RecipeIngredientMeasurement::REFERENCES
    listed = valid.map { |food| references[RecipeIngredientMeasurement.lookup_key(food["name"])] }
    if (index = duplicate_mung_bean_step(listed, steps))
      errors << { path: "#{path}.steps[#{index}]", code: "mung_bean_preparation",
        hint: "List this batch of mung beans once, using one measured amount before or after cooking. Match the steps to that amount and preparation without guessing the cooked yield." }
    end
    steps.each_with_index do |step, i|
      if step.match?(UNMEASURED_OIL)
        errors << { path: "#{path}.steps[#{i}]", code: "unmeasured_oil", hint: MealIngredientRules::OIL_HINT }
      end

      step.scan(VEGETABLE_ACTION).flatten.each do |word|
        name = word.downcase
        next if listed.include?(references.fetch(name))

        errors << { path: "#{path}.steps[#{i}]", code: "unlisted_ingredient", hint: "Remove the unlisted #{name} from this step. Keep the other listed foods." }
      end
    end
    errors.uniq
  end

  def duplicate_mung_bean_step(listed, steps)
    return unless listed.include?(DRY_MUNG_BEANS) && listed.include?(BOILED_MUNG_BEANS)
    return if listed.count(BOILED_MUNG_BEANS) == 1 && steps.any?(SEPARATE_MUNG_BEAN_BATCH)

    steps.index { |step| step.match?(MUNG_BEAN_BATCH_LINK) }
  end

  def chicken_temperature_check?(steps)
    cooking_started = false
    steps.each do |instruction|
      step, serving = instruction.partition(/\b(?:serve|ihain)\b/i)
      cooking_started ||= chicken_cooking_step?(step)
      return true if cooking_started && chicken_temperature_step?(step)
      return false if serving.present?
    end
    false
  end

  def chicken_cooking_step?(step)
    action = step.match(CHICKEN_COOKING)
    return false unless action
    return false if action.pre_match.match?(/\b(?:not|never|skip|thermometer)\b/i) || action.pre_match.match?(CHICKEN_TEMPERATURE)
    return true unless action[1].casecmp?("add")

    action.post_match.match?(/
      \A(?:\s+(?:breast|thigh|pieces))*(?:\s+to\s+the\s+(?:pan|pot|skillet|wok))?
      \s+and\s+cook(?:\s+(?:it|until|for)\b|[.,;]|\z)
    /ix)
  end

  def chicken_temperature_step?(step)
    return false unless step.match?(/\bthermometer\b/i) && step.match?(/\binternal(?:ly)?\b/i)
    return false if step.match?(/\b(?:not|never|skip|below)\b/i)

    check = step.match(CHICKEN_TEMPERATURE)
    check && check[1].to_f >= (check[2].upcase == "C" ? 74 : 165)
  end

  def repeats_raw_weight?(food, steps)
    return false unless %w[g gram grams gramo].include?(food["unit"].strip.downcase)

    steps.any? do |step|
      weight = step[COOKED_WEIGHT, 1]
      weight && weight.to_f == food["quantity"]
    end
  end

  def rice_cooked_first?(steps)
    steps.each do |step|
      next unless step.match?(/\b(?:rice|bigas|kanin)\b/i)
      return true if step.match?(COOK_RICE)
      return false if step.match?(/\b(?:serve|fry|fried|cooked|kanin)\b/i)
    end
    false
  end

  def fish_cue?(steps, fish)
    steps.each_with_index.any? do |step, index|
      mention = step.match(fish)
      next false unless mention

      following = steps[index + 1].to_s
      mention.post_match.match?(FISH_CUE) ||
        (following.match?(/\A\s*(?:cook|grill|simmer|fry|steam|bake)\s+(?:it\s+)?until\b/i) && following.match?(FISH_CUE))
    end
  end

  def complete_day?(meals)
    return false unless meals.is_a?(Array) && meals.size == 3

    types = meals.filter_map do |meal|
      meal["meal_type"].downcase if meal.is_a?(Hash) && meal["meal_type"].is_a?(String)
    end
    types.sort == MealPlanRecipe.meal_types.keys.sort
  end

  def single_line?(value)
    value.is_a?(String) && value.present? && !value.match?(/\R|[[:cntrl:]]/)
  end

  def text_issue(value, path, step: false)
    return { path: path, code: "invalid_text" } unless single_line?(value)
    return { path: path, code: "remove_numbering" } if step && value.match?(NUMBERED_STEP_PREFIX)

    code = @policy.issue_for_text(value)
    { path: path, code: code, hint: POLICY_HINTS.fetch(code) } if code
  end

  def rice_correction
    return "Remove rice from the ingredients and steps." unless MealIngredientRules.available?("cooked white rice", @policy)

    MealIngredientRules::RICE_MATCH_HINT
  end

  def ingredient_issue(food, path, steps)
    return { path: path, code: "invalid_ingredient" } unless food.is_a?(Hash)

    name, quantity, unit = food.values_at("name", "quantity", "unit")
    return { path: "#{path}.name", code: "missing_name" } unless single_line?(name)
    return { path: "#{path}.unit", code: "missing_unit" } unless single_line?(unit)
    unless quantity.is_a?(Numeric) && quantity.to_f.finite? && quantity.positive?
      return { path: "#{path}.quantity", code: "positive_number_required" }
    end

    code = @policy.issue_for(name)
    issue = MealIngredientRules.issue_for(name, unit)
    if code && (code != "unverified_food" || !issue)
      hint = POLICY_HINTS.fetch(code)
      if code == "unverified_food"
        hint = MealIngredientRules.correction(name, steps, @policy, hint)
        hint = rice_correction if MealIngredientRules.preparation_for(name) == "raw_rice"
      end
      return { path: "#{path}.name", code: code, hint: hint }
    end
    return unless issue

    field = issue[:code] == "imprecise_unit" ? "unit" : "name"
    hint = MealIngredientRules.correction(name, steps, @policy, issue.fetch(:hint))
    issue.merge(path: "#{path}.#{field}", hint: hint)
  end
end
