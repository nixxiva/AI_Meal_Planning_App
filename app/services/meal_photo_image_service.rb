require "base64"
require "json"
require "net/http"
require "zlib"

class MealPhotoImageService
  class InvalidImage < StandardError; end

  PHOTO_EDGE = 1024
  MAX_BYTES = 5.megabytes
  PNG_SIGNATURE = "\x89PNG\r\n\x1A\n".b.freeze
  JPEG_START = "\xFF\xD8".b.freeze
  JPEG_END = "\xFF\xD9".b.freeze
  JPEG_FRAMES = [ 0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF ].freeze
  MAX_ENCODED_BYTES = 4 * ((MAX_BYTES + 2) / 3)
  CLOUDFLARE_MODEL = "@cf/black-forest-labs/flux-2-klein-4b"

  def generate(snapshot)
    prompt = prompt_for(snapshot)
    cloudflare = CloudflareWorkersAi.selected?
    encoded = cloudflare ? cloudflare_image(prompt) : openai_image(prompt)
    raise InvalidImage unless encoded.is_a?(String) && encoded.bytesize <= MAX_ENCODED_BYTES

    bytes = Base64.strict_decode64(encoded)
    raise InvalidImage unless valid_png?(bytes) || (cloudflare && valid_jpeg?(bytes))

    bytes
  rescue ArgumentError, JSON::ParserError
    raise InvalidImage
  end

  private

  def openai_image(prompt)
    client = OpenAI::Client.new(access_token: ENV["OPENAI_API_KEY"], request_timeout: 120)
    response = client.images.generate(parameters: {
      model: "gpt-image-2.6-flare",
      n: 1,
      size: "#{PHOTO_EDGE}x#{PHOTO_EDGE}",
      quality: "high",
      output_format: "png",
      prompt: prompt
    })
    response.dig("data", 0, "b64_json")
  end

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
    connection.read_timeout = 240
    connection.write_timeout = 15
    connection.max_retries = 0

    body = +""
    connection.request(request) do |response|
      raise InvalidImage unless response.is_a?(Net::HTTPSuccess)

      response.read_body do |chunk|
        raise InvalidImage if body.bytesize + chunk.bytesize > MAX_ENCODED_BYTES + 16.kilobytes

        body << chunk
      end
    end
    result = JSON.parse(body)
    image = result["result"] if result.is_a?(Hash) && result["success"] == true
    image["image"] if image.is_a?(Hash)
  end

  def prompt_for(snapshot)
    title = snapshot.fetch("title").to_s[0, 140]
    ingredients = snapshot.fetch("ingredients").first(25).map do |name, quantity, unit|
      [ quantity.to_s[0, 18], unit.to_s[0, 20], name.to_s[0, 80] ].reject(&:empty?).join(" ")
    end
    <<~PROMPT
      Create a high-resolution, photorealistic cookbook photograph of one serving of #{title}, prepared and ready to eat.
      Use only these recipe ingredients in plausible proportions: #{ingredients.join(", ")}.
      Show ingredients as they look after cooking. Keep seasonings naturally mixed in or lightly sprinkled.
      Shoot from a close three-quarter angle, about 45 degrees above the table.
      Let the bowl or plate fill most of the square frame with the rim visible and a narrow border around it.
      Set the dish in off-white matte ceramic over warm neutral linen with soft side window light and gentle shadows.
      Keep the food sharp and recognizable. Show the cooked textures and natural ingredient colors clearly.
      Let the background fall gently out of focus so the food reads clearly at thumbnail size.
      Exclude unlisted garnishes, props, people, text, logos, artificial shine, and illustration or CGI styling.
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
