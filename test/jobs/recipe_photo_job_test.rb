require "test_helper"
require "minitest/mock"
require "zlib"

class RecipePhotoJobTest < ActiveJob::TestCase
  self.fixture_table_names = []
  ACCOUNT_ID = "0123456789abcdef0123456789abcdef"

  setup do
    @user = User.new(email: "photo-pilot@example.test", password: "password123",
      first_name: "Photo", last_name: "Pilot", role: "member")
    @user.skip_confirmation!
    @user.save!

    @pilot_environment = {}
    {
      "MEAL_PHOTO_QUEUE_ENABLED" => "1",
      "MEAL_PHOTO_PILOT_USER_IDS" => @user.id.to_s,
      "MEAL_PHOTO_PILOT_MAX_ATTEMPTS" => "1",
      "MEAL_AI_PROVIDER" => "openai",
      "CLOUDFLARE_ACCOUNT_ID" => ACCOUNT_ID,
      "CLOUDFLARE_API_TOKEN" => "test-image-token"
    }.each do |key, value|
      @pilot_environment[key] = ENV[key]
      ENV[key] = value
    end
    @bytes = build_png
  end

  teardown do
    @pilot_environment&.each { |key, value| ENV[key] = value }
  end

  test "a duplicate job keeps the saved image and consumes the pilot budget once" do
    photo = create_photo
    calls = 0
    bytes = @bytes
    service = Object.new
    service.define_singleton_method(:generate) do |snapshot|
      calls += 1
      raise "Unexpected recipe" unless snapshot.fetch("title") == "Breakfast bowl"

      bytes
    end

    MealPhotoImageService.stub(:new, service) do
      GenerateRecipePhotoJob.perform_now(photo.id)
      GenerateRecipePhotoJob.perform_now(photo.id)
      GenerateRecipePhotoJob.perform_now(create_photo.id)
    end

    assert_equal 1, calls
    assert_predicate photo.reload, :ready?
    assert_equal @bytes, photo.image.download
    assert_equal 1, RecipePhoto::PilotBudget.find(1).attempts
  ensure
    photo&.image&.purge
  end

  test "a timed-out provider result is terminal even if the job is restarted" do
    photo = create_photo
    calls = 0
    service = Object.new
    service.define_singleton_method(:generate) do |_snapshot|
      calls += 1
      raise Faraday::TimeoutError
    end

    MealPhotoImageService.stub(:new, service) do
      GenerateRecipePhotoJob.perform_now(photo.id)
      GenerateRecipePhotoJob.perform_now(photo.id)
    end

    assert_equal 1, calls
    assert_predicate photo.reload, :failed?
    assert_not photo.image.attached?
    assert_equal 1, RecipePhoto::PilotBudget.find(1).attempts
  end

  test "a member outside the old pilot can have a photo when photos are enabled" do
    ENV.delete("MEAL_PHOTO_PILOT_USER_IDS")
    photo = create_photo

    assert photo.reserve_dispatch!
    assert_equal 1, RecipePhoto::PilotBudget.find(1).attempts
  end

  test "an absent attempt cap does not reserve a provider call" do
    ENV.delete("MEAL_PHOTO_PILOT_MAX_ATTEMPTS")
    photo = create_photo

    assert_not photo.reserve_dispatch!
    assert_predicate photo.reload, :failed?
    assert_nil RecipePhoto::PilotBudget.find_by(id: 1)
  end

  test "a pending legacy photo cannot reserve a provider call" do
    photo = create_photo(snapshot: legacy_snapshot)

    assert_not photo.reserve_dispatch!
    assert_predicate photo.reload, :failed?
    assert_nil RecipePhoto::PilotBudget.find_by(id: 1)
  end

  test "an expired dispatch with an uploaded image is published without a provider request" do
    photo = create_photo
    assert photo.reserve_dispatch!
    blob = ActiveStorage::Blob.create_and_upload!(
      key: "recipe-photos/#{photo.request_key}/meal.png", io: StringIO.new(@bytes), filename: "meal.png",
      content_type: "image/png", identify: false, metadata: { analyzed: true }
    )
    photo.update!(dispatched_at: 6.minutes.ago)

    MealPhotoImageService.stub(:new, -> { flunk "A saved upload must skip the provider" }) do
      RecoverRecipePhotosJob.perform_now
    end

    assert_predicate photo.reload, :ready?
    assert_equal blob.id, photo.image.blob.id
    assert_equal @bytes, photo.image.download
  ensure
    blob&.purge unless photo&.image&.attached?
    photo&.image&.purge
  end

  test "Cloudflare sends and saves a 1536 pixel recipe photo with the selected framing" do
    expected_png = build_png(edge: 1536)
    assert_operator expected_png.bytesize, :>, 5.megabytes
    photo = create_photo
    ingredient = Ingredient.create!(ingredient_name: "rolled oats")
    photo.recipe.recipe_ingredients.create!(ingredient: ingredient, quantity: 40, unit: "g")
    photo.update!(recipe_snapshot: RecipePhoto.snapshot_for(photo.recipe))

    with_cloudflare_response(image_response(expected_png)) do |requests, connection|
      GenerateRecipePhotoJob.perform_now(photo.id)

      wire = requests.sole
      assert_match(%r{\APOST /client/v4/accounts/#{ACCOUNT_ID}/ai/run/@cf/black-forest-labs/flux-2-klein-4b HTTP/1.1\r\n}, wire)
      assert_match(/\r\nContent-Type: multipart\/form-data; boundary=/, wire)
      assert_includes wire, "Authorization: Bearer test-image-token\r\n"
      assert_includes wire, "name=\"width\"\r\n\r\n1536\r\n"
      assert_includes wire, "name=\"height\"\r\n\r\n1536\r\n"
      assert_includes wire, "55 degrees"
      assert_includes wire, "90%"
      assert_includes wire, "light natural oak"
      assert_includes wire, "blurred"
      assert_includes wire, "free of fabric"
      assert_includes wire, "Breakfast bowl"
      assert_includes wire, "40 g rolled oats"
      assert_includes wire, "Cook and serve."
      assert connection.use_ssl
      assert_equal 0, connection.max_retries
    end

    assert_predicate photo.reload, :ready?
    assert_equal expected_png, photo.image.download

    response = fetch_photo(photo)
    assert_equal 200, response.status
    assert_equal expected_png, response.body.b

  ensure
    photo&.image&.purge
  end

  test "Cloudflare JPEG images keep their original media type" do
    bytes = build_jpeg(edge: 1536)
    photo = create_photo

    with_cloudflare_response(image_response(bytes)) { GenerateRecipePhotoJob.perform_now(photo.id) }

    response = fetch_photo(photo)
    assert_equal 200, response.status
    assert_equal "image/jpeg", response.media_type
    assert_equal bytes, response.body.b
  ensure
    photo&.image&.purge
  end

  test "incorrect dimensions corrupt images and unsuccessful payloads are rejected" do
    snapshot = create_photo.recipe_snapshot
    wrong_size = build_png(edge: 1024)
    [ image_response(wrong_size), image_response(build_jpeg(edge: 1536).chop), { "success" => true, "result" => [] } ].each do |payload|
      with_cloudflare_response(payload) do
        assert_raises(MealPhotoImageService::InvalidImage) { MealPhotoImageService.new.generate(snapshot) }
      end
    end
  end

  test "an exhausted Cloudflare allowance stops without retrying or falling back" do
    photo = create_photo
    limited = Net::HTTPTooManyRequests.new("1.1", "429", "Too Many Requests")
    with_cloudflare_response({ "errors" => [ { "code" => 3036 } ] }, http_response: limited) do |requests|
      GenerateRecipePhotoJob.perform_now(photo.id)
      GenerateRecipePhotoJob.perform_now(photo.id)
      assert_equal 1, requests.length
    end

    assert_predicate photo.reload, :failed?
    assert_not photo.image.attached?
  end

  test "an overlong recipe does not reach the provider with missing details" do
    snapshot = { "title" => "Rice bowl", "ingredients" => [ [ "rice", "100", "g" ] ], "instructions" => "Stir. " * 6_000 }

    Net::HTTP.stub(:new, ->(*) { flunk "Overlong recipe text must not reach the image provider" }) do
      assert_raises(MealPhotoImageService::InvalidImage) { MealPhotoImageService.new.generate(snapshot) }
    end
  end

  test "an absent Cloudflare token stops at the provider boundary" do
    ENV.delete("CLOUDFLARE_API_TOKEN")
    photo = create_photo

    Net::HTTP.stub(:new, ->(*) { flunk "Missing credentials must not reach the client" }) do
      OpenAI::Client.stub(:new, ->(*) { flunk "Photos must not fall back to OpenAI" }) do
        GenerateRecipePhotoJob.perform_now(photo.id)
      end
    end

    assert_predicate photo.reload, :failed?
    assert_not photo.image.attached?
  end

  test "a ready legacy JPEG still serves its original bytes" do
    photo = create_photo(snapshot: legacy_snapshot)
    bytes = build_jpeg
    photo.image.attach(io: StringIO.new(bytes), filename: "meal.jpg", content_type: "image/jpeg", identify: false)
    photo.ready!
    ENV.delete("MEAL_PHOTO_QUEUE_ENABLED")

    response = fetch_photo(photo)
    assert_equal 200, response.status
    assert_equal "image/jpeg", response.media_type
    assert_equal bytes, response.body.b
  ensure
    photo&.image&.purge
  end

  test "a preparation edit hides a previously ready photo" do
    photo = create_photo
    photo.image.attach(io: StringIO.new(@bytes), filename: "meal.png", content_type: "image/png", identify: false)
    photo.ready!
    assert_equal 200, fetch_photo(photo).status

    photo.recipe.update!(instructions: "Serve without cooking.")

    assert_equal 404, fetch_photo(photo).status
  ensure
    photo&.image&.purge
  end

  private

  def image_response(bytes)
    { "success" => true, "result" => { "image" => Base64.strict_encode64(bytes) } }
  end

  def with_cloudflare_response(payload, http_response: Net::HTTPOK.new("1.1", "200", "OK"))
    requests = []
    response_body = JSON.generate(payload)
    http_response.define_singleton_method(:read_body) { |&read| read.call(response_body) }
    connection = Struct.new(:use_ssl, :open_timeout, :read_timeout, :write_timeout, :max_retries).new
    connection.define_singleton_method(:request) do |request, &block|
      wire = StringIO.new
      request.exec(Net::BufferedIO.new(wire), "1.1", request.path)
      requests << wire.string
      block.call(http_response)
    end

    Net::HTTP.stub(:new, connection) do
      OpenAI::Client.stub(:new, ->(*) { flunk "Photos must not fall back to OpenAI" }) do
        yield requests, connection
      end
    end
  end

  def fetch_photo(photo)
    client_session = ActionDispatch::Integration::Session.new(Rails.application)
    claims = { sub: @user.id.to_s, jti: @user.jti, scp: "api_v1_user", exp: 1.hour.from_now.to_i }
    token = JWT.encode(claims, Rails.application.credentials.devise_jwt_secret_key!, "HS256")
    client_session.get("/api/v1/recipes/#{photo.recipe_id}/photo", headers: { "Authorization" => "Bearer #{token}" })
    client_session.response
  end

  def build_jpeg(edge: 1024)
    # Both Huffman tables use a single zero code, so each blank block takes two zero bits.
    empty_code = [ 1, *Array.new(15, 0), 0 ].pack("C*")
    blocks = (edge / 8)**2
    "\xFF\xD8".b +
      jpeg_segment(0xDB, "\0".b + "\1".b * 64) +
      jpeg_segment(0xC0, [ 8, edge, edge, 1, 1, 0x11, 0 ].pack("Cn2C4")) +
      jpeg_segment(0xC4, "\0".b + empty_code + "\x10".b + empty_code) +
      jpeg_segment(0xDA, [ 1, 1, 0, 0, 63, 0 ].pack("C*")) +
      "\0".b * (blocks / 4) +
      "\xFF\xD9".b
  end

  def jpeg_segment(marker, data)
    [ 0xFF, marker, data.bytesize + 2 ].pack("CCn") + data
  end

  def create_photo(snapshot: nil)
    recipe = @user.recipes.create!(title: "Breakfast bowl", instructions: "Cook and serve.")
    RecipePhoto::PilotBudget.claim!([ recipe.id ]) if snapshot.nil? && RecipePhoto.enabled?
    RecipePhoto.create!(recipe: recipe, recipe_snapshot: snapshot)
  end

  def legacy_snapshot
    { "title" => "Breakfast bowl", "ingredients" => [] }
  end

  def build_png(edge: 1)
    random = Random.new(3)
    rows = Array.new(edge) { "\0".b + random.bytes(edge * 4) }.join
    MealPhotoImageService::PNG_SIGNATURE +
      png_chunk("IHDR", [ edge, edge, 8, 6, 0, 0, 0 ].pack("N2C5")) +
      png_chunk("IDAT", Zlib.deflate(rows)) +
      png_chunk("IEND", "".b)
  end

  def png_chunk(type, data)
    body = type.b + data
    [ data.bytesize ].pack("N") + body + [ Zlib.crc32(body) ].pack("N")
  end
end
