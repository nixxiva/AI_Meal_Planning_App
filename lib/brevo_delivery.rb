require "json"
require "net/http"

class BrevoDelivery
  class DeliveryError < StandardError; end

  ENDPOINT = URI("https://api.brevo.com/v3/smtp/email").freeze

  def initialize(settings)
    @api_key = settings.fetch(:api_key)
    @sender_email = settings.fetch(:sender_email)
  end

  def deliver!(message)
    sender = { email: @sender_email }
    display_name = message[:from]&.display_names&.first
    sender[:name] = display_name if display_name.present?

    payload = {
      sender: sender,
      to: message.to.map { |email| { email: email } },
      subject: message.subject
    }
    if message.multipart?
      payload[:htmlContent] = message.html_part.body.decoded if message.html_part
      payload[:textContent] = message.text_part.body.decoded if message.text_part
    else
      content_key = message.mime_type == "text/html" ? :htmlContent : :textContent
      payload[content_key] = message.body.decoded
    end

    request = Net::HTTP::Post.new(ENDPOINT, "api-key" => @api_key, "Content-Type" => "application/json")
    request.body = JSON.generate(payload)
    response = Net::HTTP.start(ENDPOINT.host, ENDPOINT.port, nil, use_ssl: true,
      open_timeout: 3, write_timeout: 5, read_timeout: 5, max_retries: 0) do |http|
      http.request(request)
    end
    raise DeliveryError, "Brevo delivery failed (HTTP #{response.code})" unless response.is_a?(Net::HTTPCreated)
  rescue Timeout::Error, SocketError, IOError, SystemCallError, OpenSSL::SSL::SSLError, Net::ProtocolError => error
    raise DeliveryError, "Brevo delivery failed (#{error.class})", cause: nil
  end
end
