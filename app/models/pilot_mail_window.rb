class PilotMailWindow < ApplicationRecord
  TAKE_SQL = <<~SQL.freeze
    INSERT INTO pilot_mail_windows (id, attempts, expires_at)
    VALUES ($1, 1, $2)
    ON CONFLICT (id) DO UPDATE SET
      attempts = CASE WHEN pilot_mail_windows.expires_at <= $3 THEN 1 ELSE pilot_mail_windows.attempts + 1 END,
      expires_at = CASE WHEN pilot_mail_windows.expires_at <= $3 THEN EXCLUDED.expires_at ELSE pilot_mail_windows.expires_at END
    WHERE pilot_mail_windows.expires_at <= $3 OR pilot_mail_windows.attempts < $4
    RETURNING 1
  SQL

  def self.take(key, limit:, period:, now: Time.current)
    timestamp_type = type_for_attribute("expires_at")
    binds = [
      ActiveRecord::Relation::QueryAttribute.new("id", key, type_for_attribute("id")),
      ActiveRecord::Relation::QueryAttribute.new("expires_at", now + period, timestamp_type),
      ActiveRecord::Relation::QueryAttribute.new("now", now, timestamp_type),
      ActiveRecord::Relation::QueryAttribute.new("limit", limit, type_for_attribute("attempts"))
    ]

    with_connection { |connection| connection.exec_query(TAKE_SQL, "Take a pilot mail slot", binds).any? }
  end
end
