require "aws-sdk-core"
require "base64"
require "json"
require "net/http"

class SupabasePhotoCredentials
  include Aws::CredentialProvider

  class Unavailable < StandardError; end
  class InvalidSession < Unavailable; end

  Session = Data.define(:credentials, :refresh_token, :expires_at, :renew_at)
  REAUTHENTICATE_CODES = %w[refresh_token_not_found refresh_token_already_used session_not_found session_expired].freeze
  RETRY_DELAY = 5
  RENEWAL_WINDOW = 30

  def initialize(endpoint:)
    @project_ref = project_ref_for(endpoint)
    @anon_key = setting("MEAL_PHOTO_SUPABASE_ANON_KEY").strip
    validate_anon_key!
    @email = setting("MEAL_PHOTO_SUPABASE_EMAIL").strip
    @password = setting("MEAL_PHOTO_SUPABASE_PASSWORD")
    @token_url = URI("https://#{@project_ref}.supabase.co/auth/v1/token")
    @mutex = Mutex.new
  end

  def set?
    true
  end

  def credentials
    @mutex.synchronize do
      now = Time.now
      return @session.credentials if @session && now < @session.renew_at

      renew_session unless @retry_at && now < @retry_at
      return @session.credentials if session_valid?

      raise Unavailable, "Supabase photo storage authentication is temporarily unavailable"
    end
  end

  def inspect
    "#<#{self.class.name}>"
  end

  private

  def project_ref_for(endpoint)
    uri = URI.parse(endpoint.to_s)
    project = /\A([a-z0-9]+)\.storage\.supabase\.co\z/.match(uri.host.to_s)
    if project && uri.is_a?(URI::HTTPS) && uri.port == 443 && uri.path == "/storage/v1/s3" &&
        uri.userinfo.nil? && uri.query.nil? && uri.fragment.nil?
      return project[1]
    end

    raise ArgumentError, "MEAL_PHOTO_S3_ENDPOINT must be the Supabase HTTPS S3 endpoint"
  rescue URI::InvalidURIError
    raise ArgumentError, "MEAL_PHOTO_S3_ENDPOINT must be the Supabase HTTPS S3 endpoint", cause: nil
  end

  def setting(name)
    value = ENV[name]
    raise ArgumentError, "#{name} must be set for Supabase photo storage" if value.to_s.strip.empty?

    value
  end

  def validate_anon_key!
    match = /\A[A-Za-z0-9_-]+\.([A-Za-z0-9_-]+)\.[A-Za-z0-9_-]+\z/.match(@anon_key)
    claims = begin
      json_object(Base64.urlsafe_decode64(match[1])) if match
    rescue ArgumentError
      nil
    end
    return if claims && claims["role"] == "anon" && claims["ref"] == @project_ref

    raise ArgumentError, "MEAL_PHOTO_SUPABASE_ANON_KEY must be this project's legacy anon key", cause: nil
  end

  def session_valid?
    @session && Time.now < @session.expires_at
  end

  def renew_session
    @session = authenticate
    @retry_at = nil
  rescue Unavailable
    @retry_at = Time.now + RETRY_DELAY
    raise unless session_valid?
  end

  def authenticate
    if @session
      begin
        return request_session("refresh_token", refresh_token: @session.refresh_token)
      rescue InvalidSession
        @session = nil
      end
    end

    request_session("password", email: @email, password: @password)
  end

  def request_session(grant, payload)
    started_at = Time.now
    uri = @token_url.dup
    uri.query = URI.encode_www_form(grant_type: grant)
    request = Net::HTTP::Post.new(uri, "apikey" => @anon_key, "Content-Type" => "application/json")
    request.body = JSON.generate(payload)
    response = Net::HTTP.start(uri.host, uri.port, nil, use_ssl: true,
      open_timeout: 3, write_timeout: 5, read_timeout: 5, max_retries: 0) do |http|
      http.request(request)
    end
    body = json_object(response.body)
    unless response.is_a?(Net::HTTPSuccess)
      if grant == "refresh_token" && response.code != "429" && response.code.start_with?("4") &&
          REAUTHENTICATE_CODES.include?(body&.fetch("error_code", nil))
        raise InvalidSession, "Supabase photo storage session is no longer valid"
      end

      raise Unavailable, "Supabase photo storage authentication failed (HTTP #{response.code})"
    end

    build_session(body, started_at)
  rescue Timeout::Error, SocketError, IOError, SystemCallError, OpenSSL::SSL::SSLError, Net::ProtocolError => error
    raise Unavailable, "Supabase photo storage authentication failed (#{error.class})", cause: nil
  end

  def build_session(body, started_at)
    access_token, refresh_token, lifetime = body&.values_at("access_token", "refresh_token", "expires_in")
    unless access_token.is_a?(String) && /\A[A-Za-z0-9._-]+\z/.match?(access_token) &&
        refresh_token.is_a?(String) && !refresh_token.empty? && lifetime.is_a?(Integer) && lifetime.positive?
      raise Unavailable, "Supabase photo storage returned an invalid session"
    end

    expires_at = started_at + lifetime
    expires_at = [ expires_at, Time.at(body["expires_at"]) ].min if body["expires_at"].is_a?(Integer)
    remaining = expires_at - Time.now
    raise Unavailable, "Supabase photo storage returned an expired session" unless remaining.positive?

    credentials = Aws::Credentials.new(@project_ref, @anon_key, access_token)
    Session.new(credentials, refresh_token, expires_at, expires_at - [ RENEWAL_WINDOW, remaining / 2 ].min)
  end

  def json_object(content)
    object = JSON.parse(content.to_s)
    object if object.is_a?(Hash)
  rescue JSON::ParserError
    nil
  end
end
