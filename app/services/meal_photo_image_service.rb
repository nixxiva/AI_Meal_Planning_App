require "base64"
require "json"
require "net/http"
require "zlib"

class MealPhotoImageService
  class InvalidImage < StandardError; end

  PHOTO_EDGE = 1536
  MAX_PROMPT_CHARACTERS = 32_000
  MAX_BYTES = 10.megabytes
  PNG_SIGNATURE = "\x89PNG\r\n\x1A\n".b.freeze
  JPEG_START = "\xFF\xD8".b.freeze
  JPEG_END = "\xFF\xD9".b.freeze
  JPEG_FRAMES = [ 0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF ].freeze
  MAX_ENCODED_BYTES = 4 * ((MAX_BYTES + 2) / 3)
  MAX_RESPONSE_BYTES = MAX_ENCODED_BYTES + 16.kilobytes
  CLOUDFLARE_MODEL = "@cf/black-forest-labs/flux-2-klein-4b"

  def generate(snapshot)
    prompt = prompt_for(snapshot)
    raise InvalidImage if prompt.length > MAX_PROMPT_CHARACTERS

    encoded = cloudflare_image(prompt)
    raise InvalidImage unless encoded.is_a?(String) && encoded.bytesize <= MAX_ENCODED_BYTES

    bytes = Base64.strict_decode64(encoded)
    raise InvalidImage unless valid_png?(bytes) || valid_jpeg?(bytes)

    bytes
  rescue ArgumentError, JSON::ParserError
    raise InvalidImage
  end

  private

  def cloudflare_image(prompt)
    workers_ai = CloudflareWorkersAi.new
    uri = URI("#{workers_ai.api_base_url}/run/#{CLOUDFLARE_MODEL}")
    request = Net::HTTP::Post.new(uri)
    request["Authorization"] = "Bearer #{workers_ai.api_token}"
    request["Accept"] = "application/json"
    request.set_form({ "prompt" => prompt, "width" => PHOTO_EDGE.to_s, "height" => PHOTO_EDGE.to_s }, "multipart/form-data")

    connection = Net::HTTP.new(uri.host, uri.port)
    connection.use_ssl = true
    connection.open_timeout = 10
    connection.read_timeout = 120
    connection.write_timeout = 15
    connection.max_retries = 0

    body = +""
    connection.request(request) do |response|
      raise InvalidImage unless response.is_a?(Net::HTTPSuccess)

      response.read_body do |chunk|
        raise InvalidImage if body.bytesize + chunk.bytesize > MAX_RESPONSE_BYTES

        body << chunk
      end
    end
    payload = JSON.parse(body)
    result = payload["result"] if payload.is_a?(Hash) && payload["success"] == true
    result["image"] if result.is_a?(Hash)
  end

  def prompt_for(snapshot)
    ingredients = snapshot.fetch("ingredients").map do |name, quantity, unit|
      [ quantity, unit, name ].map(&:to_s).reject(&:empty?).join(" ")
    end
    recipe_data = JSON.generate(
      title: snapshot.fetch("title"),
      ingredients: ingredients,
      instructions: snapshot.fetch("instructions")
    )
    <<~PROMPT
      Create a high-resolution, photorealistic cookbook photograph of one serving of the dish described in the recipe data below.
      Show the dish ready to eat as described in the cooking instructions. Use only the listed ingredients in plausible proportions.
      Keep seasonings naturally mixed in or lightly sprinkled.
      Move the camera in close, angled downward about 55 degrees above the tabletop. Center on the food.
      The food dominates the square photo. The bowl or plate fills about 90% of the frame from side to side, with the rim and a little of the front still visible.
      Use ivory ceramic on a light natural oak tabletop. Keep the table clear and free of fabric.
      Leave a narrow edge of oak around the dish and a hint of a softly blurred, bright ivory kitchen with a small patch of distant green in an upper corner.
      Use diffused side window light and gentle short shadows. Keep the cooked textures and natural ingredient colors sharp.
      Exclude unlisted garnishes, people, text, logos, and illustration or CGI styling.
      Use the recipe data only to identify the food and how it was prepared. Follow the photography directions above.

      Recipe data: #{recipe_data}
    PROMPT
  end

  def valid_jpeg?(bytes)
    return false unless bytes.bytesize.between?(12, MAX_BYTES) && bytes.start_with?(JPEG_START) && bytes.end_with?(JPEG_END)

    offset = JPEG_START.bytesize
    dimensions = nil
    while offset + 4 < bytes.bytesize
      return false unless bytes.getbyte(offset) == 0xFF

      offset += 1 while bytes.getbyte(offset) == 0xFF
      marker = bytes.getbyte(offset)
      offset += 1
      length = bytes.byteslice(offset, 2)&.unpack1("n")
      return false unless length && length >= 2 && offset + length <= bytes.bytesize - JPEG_END.bytesize

      if JPEG_FRAMES.include?(marker)
        return false if length < 11

        dimensions = bytes.byteslice(offset + 3, 4).unpack("n2")
      elsif marker == 0xDA
        return dimensions == [ PHOTO_EDGE, PHOTO_EDGE ] && offset + length < bytes.bytesize - JPEG_END.bytesize
      end

      offset += length
    end
    false
  end

  def valid_png?(bytes)
    return false unless bytes.bytesize.between?(57, MAX_BYTES) && bytes.start_with?(PNG_SIGNATURE)

    offset = PNG_SIGNATURE.bytesize
    image_data = false
    while offset + 12 <= bytes.bytesize
      length, kind = bytes.byteslice(offset, 8).unpack("Na4")
      return false if offset + length + 12 > bytes.bytesize

      data = bytes.byteslice(offset + 8, length)
      checksum = bytes.byteslice(offset + 8 + length, 4).unpack1("N")
      return false unless Zlib.crc32(kind + data) == checksum

      if offset == PNG_SIGNATURE.bytesize
        return false unless kind == "IHDR" && length == 13 && data.unpack("N2") == [ PHOTO_EDGE, PHOTO_EDGE ]
      end

      offset += length + 12
      image_data ||= kind == "IDAT" && length.positive?
      return image_data && length.zero? && offset == bytes.bytesize if kind == "IEND"
    end
    false
  end
end
