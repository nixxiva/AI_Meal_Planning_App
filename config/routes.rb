Rails.application.routes.draw do
  get "up" => "rails/health#show", as: :rails_health_check

  namespace :api do
    namespace :v1 do
      get "food_preferences/options", to: "food_preferences#options"
      devise_for :users,
                 path: "",
                 path_names: {
                   sign_in: "login",
                   sign_out: "logout",
                   registration: "signup"
                 },
                 controllers: {
                   sessions: "api/v1/users/sessions",
                   registrations: "api/v1/users/registrations",
                   confirmations: "api/v1/users/confirmations",
                   passwords: "api/v1/users/passwords"
                 }

      resources :users, only: [ :show ], controller: "users/user_profiles" do
        # user_profile route
        resource :user_profile, only: [ :show, :update, :destroy ], controller: "users/user_profiles"
        get "energy_profile", to: "users/energy_profiles#show"
        put "energy_profile", to: "users/energy_profiles#update"
        delete "energy_profile", to: "users/energy_profiles#destroy"
        resources :ingredients, only: [ :index, :show ] # ingredients JSON
        resources :pantry_items, only: [ :index, :create, :update, :destroy ]
        resources :meal_plans, only: [ :index, :create, :show, :destroy ] do # endpoint for generate meal
          collection do
            post :generate
            get :generation_status
          end
          resources :meal_plan_recipes, only: [ :create, :destroy ]
        end
        resources :meal_logs, only: [ :index, :create, :update, :destroy ] do
          collection do
            get :today_totals
            get :today
          end
        end
        resources :disliked_ingredients, only: [ :create, :destroy ], controller: "disliked_ingredients"
        resources :allergies, only: [ :index, :create, :destroy ], controller: "allergies"
        resources :dietary_preferences, only: [ :index, :create, :destroy ], controller: "dietary_preferences"
      end

      # Ingredients management (global/admin level)
      resources :ingredients, only: [ :index, :show, :create, :update, :destroy ] do
        collection do
          post :search_nutritionix
          get :search
        end
      end

      # Non-nested
      resources :recipes, only: [ :index, :show, :update, :create, :destroy ] do
        member do
          get :photo
          post :rate
          post :adjust
        end
      end
      post "recipes/:recipe_id/ingredients/:recipe_ingredient_id/swap_suggestion",
        to: "recipes#swap_suggestion", constraints: { recipe_id: /[1-9][0-9]*/, recipe_ingredient_id: /[1-9][0-9]*/ }

      resources :health_goals, only: [ :index ]
    end
  end
end
