class MeasuredMealDraft
  def initialize(meals)
    @reviewed = meals.index_by { |meal| meal.fetch("meal_type") }
  end

  def prompt
    <<~PROMPT
      Organize the reviewed cooking sentences into recipe steps.
      Return the same JSON array, with breakfast, lunch and dinner exactly once. Copy each title and ingredient name, quantity and unit.
      Keep each cooking sentence intact and in order. You may join adjacent sentences into one step with a space.
      Leave the step strings unnumbered. Add no directions, foods, amounts or text outside the JSON.
      Reviewed meal plan: #{@reviewed.values.to_json}
    PROMPT
  end

  def correction(issues)
    "#{prompt}\nRestore the reviewed content. Fix these errors: #{issues.to_json}"
  end

  # The meal validator has already checked the response shape.
  def issues(meals)
    meals.filter_map do |meal|
      slot = meal.fetch("meal_type").downcase
      recipe = meal.fetch("recipe")
      reviewed = @reviewed.fetch(slot).fetch("recipe")
      if recipe["title"] != reviewed["title"] || ingredient_rows(recipe) != ingredient_rows(reviewed)
        { path: "#{slot}.recipe", code: "measured_recipe_changed",
          hint: "Copy the reviewed title and exact ingredient names, quantities and units." }
      elsif !reviewed_steps?(recipe.fetch("steps"), reviewed.fetch("steps"))
        { path: "#{slot}.recipe.steps", code: "measured_steps_changed",
          hint: "Use only the reviewed cooking sentences in order. You may group adjacent sentences." }
      end
    end
  end

  def assemble(meals)
    drafted = meals.index_by { |meal| meal.fetch("meal_type").downcase }
    @reviewed.map do |slot, meal|
      steps = drafted.fetch(slot).dig("recipe", "steps").map(&:squish)
      meal.merge("recipe" => meal.fetch("recipe").merge("steps" => steps))
    end
  end

  private

  def ingredient_rows(recipe)
    recipe.fetch("ingredients").map { |row| row.values_at("name", "quantity", "unit") }.sort
  end

  def reviewed_steps?(steps, reviewed)
    remaining = reviewed.dup
    steps.all? do |step|
      actual = step.squish
      expected = remaining.shift
      while expected && remaining.any? && actual.start_with?("#{expected} ")
        expected = "#{expected} #{remaining.shift}"
      end
      actual == expected
    end && remaining.empty?
  end
end
