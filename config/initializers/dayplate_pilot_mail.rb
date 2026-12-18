if Rails.env.production?
  Rails.application.config.to_prepare do
    signup_mode = ENV.fetch("DAYPLATE_SIGNUP_MODE", "invite_only")
    unless %w[invite_only public].include?(signup_mode)
      raise ArgumentError, "DAYPLATE_SIGNUP_MODE must be invite_only or public"
    end

    entries = ENV.fetch("DAYPLATE_PILOT_ALLOWED_EMAILS", "").split(",", -1)
    emails = entries.map { |entry| PilotMailAccess.normalize_email(entry) }
    if emails.any?(&:nil?) || (signup_mode == "invite_only" && emails.empty?)
      raise ArgumentError, "DAYPLATE_PILOT_ALLOWED_EMAILS must contain valid comma-separated addresses"
    end

    limit = Integer(ENV.fetch("DAYPLATE_PILOT_MAIL_DAILY_LIMIT", "30"), 10, exception: false)
    raise ArgumentError, "DAYPLATE_PILOT_MAIL_DAILY_LIMIT must be a positive integer" unless limit&.between?(1, 2_147_483_647)

    Rails.configuration.x.dayplate_pilot_emails = emails.to_set.freeze
    Rails.configuration.x.dayplate_pilot_mail_limit = limit
    Rails.configuration.x.dayplate_signup_mode = signup_mode
  end
end
