class PilotMailAccess
  def self.enabled?
    Rails.configuration.x.dayplate_pilot_mail_limit.present?
  end

  def self.signup_allowed?(email)
    email.present? && (Rails.configuration.x.dayplate_signup_mode == "public" ||
      Rails.configuration.x.dayplate_pilot_emails.include?(email))
  end

  def self.normalize_email(value)
    return unless value.is_a?(String) && value.bytesize <= 254 && !value.match?(/[[:cntrl:]]/)

    email = value.strip.downcase
    email if Devise.email_regexp.match?(email)
  end

  def self.permit_request?(email, ip)
    email.present? && PilotMailWindow.take(key("ip", ip), limit: 10, period: 15.minutes)
  end

  def self.reserve_delivery(email)
    now = Time.current
    PilotMailWindow.transaction(requires_new: true) do
      raise ActiveRecord::Rollback unless PilotMailWindow.take(key("email", email), limit: 1, period: 1.minute, now: now)
      unless PilotMailWindow.take(key("project", "mail"), limit: Rails.configuration.x.dayplate_pilot_mail_limit,
          period: 24.hours, now: now)
        raise ActiveRecord::Rollback
      end

      true
    end
  end

  def self.key(scope, identifier)
    OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "#{scope}:#{identifier}")
  end
  private_class_method :key
end
