require "test_helper"

class MealFoodPolicyTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  test "none is a dietary placeholder only and cannot cancel restrictions" do
    policy = MealFoodPolicy.new(dietary_preferences: [ " NONE ", "vegan" ], allergies: [ "peanut" ])
    policy.check_profile!
    assert_equal "restricted_food", policy.issue_for_text("chicken")
    assert_equal "restricted_food", policy.issue_for_text("peanut")
    [ "none", "---", "unknown allergy", nil ].each do |value|
      refute MealFoodPolicy.new(allergies: [ value ]).supported?
    end
    refute MealFoodPolicy.new(dietary_preferences: [ nil ]).supported?
    refute MealFoodPolicy.new(dietary_preferences: [ "none", "private diet" ]).supported?
  end

  test "unsupported restrictions stop before a request and do not leak profile text" do
    [ { allergies: [ "private additive" ] }, { dietary_preferences: [ "private diet" ] } ].each do |profile|
      error = assert_raises(ArgumentError) { MealFoodPolicy.new(profile).check_profile! }
      refute_includes error.message, "private"
    end
  end

  test "allergies take precedence over dislikes and include local food names and derivatives" do
    policy = MealFoodPolicy.new(allergies: [ " FISH ", "Peanuts", "shellfish", "Tree nuts", "Eggs" ],
      disliked_ingredients: [ "patis" ])
    policy.check_profile!
    [ "fish sauce", "PATIS", "grilled bangus", "fresh tilapia", "peanut oil", "mani", "hipon",
      "cashews", "large raw egg", "itlog" ].each do |food|
      assert_equal "restricted_food", policy.issue_for(food), food
    end
    assert_nil policy.issue_for("eggplant")
    assert_nil policy.issue_for_text("Slice the eggplant into rings.")
    assert_equal "restricted_food", policy.issue_for_text("Garnish with crushed peanuts.")
    assert_equal "restricted_food", policy.issue_for_text("Season with PATIS!")
  end

  test "hard restrictions reject unverified food even if a name sounds compatible" do
    policy = MealFoodPolicy.new(allergies: [ "Peanut" ])
    [ "mystery sauce", "carrots and okra", "unknown dressing", "vegetable oil" ].each do |food|
      assert_equal "unverified_food", policy.issue_for(food), food
    end
    assert_nil policy.issue_for("carrots")
    assert_nil policy.issue_for("cooked white rice")
  end

  test "check vegetarian and vegan rules in ingredient names and instructions" do
    vegetarian = MealFoodPolicy.new(dietary_preferences: [ "Vegetarian", "high protein" ])
    vegetarian.check_profile!
    assert_equal "restricted_food", vegetarian.issue_for("raw pork belly")
    assert_equal "restricted_food", vegetarian.issue_for_text("Stir in chicken broth.")
    assert_equal "restricted_food", vegetarian.issue_for("patis")
    assert_nil vegetarian.issue_for("large raw egg")

    vegan = MealFoodPolicy.new(dietary_preferences: [ "vegan" ])
    assert_equal "restricted_food", vegan.issue_for("large hard boiled egg")
    assert_equal "restricted_food", vegan.issue_for("1% milk")
    assert_equal "restricted_food", vegan.issue_for_text("Finish with honey.")
    assert_nil vegan.issue_for("fresh coconut milk")
    assert_nil vegan.issue_for_text("Stir in coconut milk and simmer.")
  end

  test "soy sauce is excluded under wheat soy and gluten restrictions" do
    [ { allergies: [ "wheat" ] }, { allergies: [ "soy" ] }, { dietary_preferences: [ "gluten-free" ] } ].each do |profile|
      policy = MealFoodPolicy.new(profile)
      policy.check_profile!
      assert_equal "restricted_food", policy.issue_for("toyo")
      assert_equal "restricted_food", policy.issue_for("shoyu")
    end
  end

  test "advisory preferences and dislikes preserve unrelated unknown foods" do
    policy = MealFoodPolicy.new(dietary_preferences: [ "Filipino cuisine" ], disliked_ingredients: [ " Garlic ", "celery" ])
    policy.check_profile!
    assert_equal "disliked_food", policy.issue_for("bawang")
    assert_equal "disliked_food", policy.issue_for_text("Add the celery.")
    assert_nil policy.issue_for("calamansi juice")
  end
end
