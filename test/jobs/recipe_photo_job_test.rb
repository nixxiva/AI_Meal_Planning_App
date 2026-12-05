require "test_helper"
require "minitest/mock"
require "zlib"

class RecipePhotoJobTest < ActiveJob::TestCase
  self.fixture_table_names = []

  setup do
    @user = User.new(email: "photo-pilot@example.test", password: "password123",
      first_name: "Photo", last_name: "Pilot", role: "member")
    @user.skip_confirmation!
    @user.save!

    @pilot_environment = {}
    { "MEAL_PHOTO_PILOT_USER_IDS" => @user.id.to_s, "MEAL_PHOTO_PILOT_MAX_ATTEMPTS" => "1" }.each do |key, value|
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

  test "the image adapter requests and stores one high-resolution square cookbook photo" do
    expected_png = build_png(edge: 1024)
    small_png = @bytes
    assert_operator expected_png.bytesize, :>, 2.megabytes
    images = Object.new
    requests = []
    images.define_singleton_method(:generate) do |parameters:|
      requests << parameters
      payload = [ expected_png, expected_png.chop, small_png ].fetch(requests.length - 1)
      { "data" => [ { "b64_json" => Base64.strict_encode64(payload) } ] }
    end
    client = Struct.new(:images).new(images)
    photo = create_photo
    snapshot = { "title" => "Oat bowl", "ingredients" => [ [ "oats", "40", "g" ] ] }

    CloudflareWorkersAi.stub(:selected?, false) do
      OpenAI::Client.stub(:new, client) do
        GenerateRecipePhotoJob.perform_now(photo.id)
        assert_raises(MealPhotoImageService::InvalidImage) { MealPhotoImageService.new.generate(snapshot) }
        assert_raises(MealPhotoImageService::InvalidImage) { MealPhotoImageService.new.generate(snapshot) }
      end
    end

    assert_predicate photo.reload, :ready?
    assert_equal expected_png, photo.image.download

    response = fetch_photo(photo)
    assert_equal 200, response.status
    assert_equal expected_png, response.body.b

    assert_equal [ "gpt-image-2.6-flare", 1, "high", "1024x1024", "png" ],
      requests.first.values_at(:model, :n, :quality, :size, :output_format)
    prompt = requests.first.fetch(:prompt)
    assert_includes prompt, "Breakfast bowl"
    assert_includes prompt, "high-resolution, photorealistic cookbook photograph"
    assert_includes prompt, "fill most of the square frame"
    assert_includes prompt, "warm neutral linen"
    assert_includes prompt, "soft side window light"
    assert_includes prompt, "Exclude unlisted garnishes"
    assert_includes requests.second.fetch(:prompt), "40 g oats"
  ensure
    photo&.image&.purge
  end

  test "Workers AI requests a square JPEG and serves its actual format" do
    verify_cloudflare_attachment(build_jpeg, "image/jpeg", "meal.jpg")
  end

  test "Workers AI can return a PNG which is stored and served as a PNG" do
    verify_cloudflare_attachment(build_png(edge: 1024), "image/png", "meal.png")
  end

  test "Workers AI rejects a wrong-sized JPEG and an unsuccessful response" do
    image = Base64.strict_encode64(build_jpeg(edge: 512))
    result = { "success" => true, "result" => { "image" => image } }
    then_failure = { "success" => false, "result" => { "image" => Base64.strict_encode64(build_jpeg) } }
    snapshot = { "title" => "Oat bowl", "ingredients" => [] }

    [ result, then_failure ].each do |response|
      with_cloudflare_response(response) do
        assert_raises(MealPhotoImageService::InvalidImage) { MealPhotoImageService.new.generate(snapshot) }
      end
    end
  end

  private

  def verify_cloudflare_attachment(bytes, content_type, filename)
    photo = create_photo
    response = { "success" => true, "result" => { "image" => Base64.strict_encode64(bytes) } }

    with_cloudflare_response(response) do |requests, connection|
      GenerateRecipePhotoJob.perform_now(photo.id)

      wire = requests.sole
      assert_match(%r{\APOST /client/v4/accounts/abc/ai/run/@cf/black-forest-labs/flux-2-klein-4b HTTP/1.1\r\n}, wire)
      assert_match(/\r\nContent-Type: multipart\/form-data; boundary=/, wire)
      assert_includes wire, "Authorization: Bearer test-token\r\n"
      assert_includes wire, "name=\"prompt\"\r\n\r\nCreate a high-resolution, photorealistic cookbook photograph"
      assert_includes wire, "name=\"width\"\r\n\r\n1024\r\n"
      assert_includes wire, "name=\"height\"\r\n\r\n1024\r\n"
      assert connection.use_ssl
      assert_equal 240, connection.read_timeout
      assert_equal 0, connection.max_retries
    end

    assert_predicate photo.reload, :ready?
    assert_equal content_type, photo.image.content_type
    assert_equal filename, photo.image.filename.to_s

    response = fetch_photo(photo)
    assert_equal 200, response.status
    assert_equal content_type, response.media_type
    assert_equal bytes, response.body.b
  ensure
    photo&.image&.purge
  end

  def with_cloudflare_response(payload)
    settings = Struct.new(:api_base_url, :api_token)
      .new("https://api.cloudflare.com/client/v4/accounts/abc/ai", "test-token")
    requests = []
    response_body = JSON.generate(payload)
    connection = Struct.new(:use_ssl, :open_timeout, :read_timeout, :write_timeout, :max_retries).new
    connection.define_singleton_method(:request) do |request, &block|
      wire = StringIO.new
      request.exec(Net::BufferedIO.new(wire), "1.1", request.path)
      requests << wire.string
      response = Net::HTTPOK.new("1.1", "200", "OK")
      response.define_singleton_method(:read_body) { |&read| read.call(response_body) }
      block.call(response)
    end

    CloudflareWorkersAi.stub(:selected?, true) do
      CloudflareWorkersAi.stub(:new, settings) do
        Net::HTTP.stub(:new, connection) do
          OpenAI::Client.stub(:new, ->(**) { flunk "Cloudflare must not call OpenAI" }) do
            yield requests, connection
          end
        end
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
    MealPhotoImageService::JPEG_START +
      jpeg_segment(0xDB, "\0".b + "\1".b * 64) +
      jpeg_segment(0xC0, [ 8, edge, edge, 1, 1, 0x11, 0 ].pack("Cn2C4")) +
      jpeg_segment(0xC4, "\0".b + empty_code + "\x10".b + empty_code) +
      jpeg_segment(0xDA, [ 1, 1, 0, 0, 63, 0 ].pack("C*")) +
      "\0".b * (blocks / 4) +
      MealPhotoImageService::JPEG_END
  end

  def jpeg_segment(marker, data)
    [ 0xFF, marker, data.bytesize + 2 ].pack("CCn") + data
  end

  def create_photo
    recipe = @user.recipes.create!(title: "Breakfast bowl", instructions: "Cook and serve.")
    RecipePhoto.create!(recipe: recipe)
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
