# frozen_string_literal: true

class SMTPProvider < ApplicationRecord

  KEY = /\A[A-Z][A-Z0-9_]{0,39}\z/

  scope :ordered, -> { order(:priority, :id) }

  validates :name, presence: true, length: { maximum: 80 }, uniqueness: true
  validates :connection_key, format: { with: KEY }, uniqueness: true
  validates :priority, numericality: { only_integer: true, in: 1..9999 }
  validates :daily_limit, numericality: { only_integer: true, in: 1..1_000_000_000 }, allow_nil: true
  validates :updated_by_id, presence: true
  validate :check_connection
  validate :normalize_domains

  def domains
    domain_list.to_s.split("\n")
  end

  def covers?(domain)
    all_domains? || domains.include?(domain)
  end

  def variable
    "POSTAL_SMTP_PROVIDER_#{connection_key}"
  end

  # A single private value binds credentials to the approved host and TLS
  # transport. The admin form cannot redirect these credentials to another host.
  def server
    return unless KEY.match?(connection_key.to_s)

    url = ENV.fetch(variable, nil)
    return if url.blank?

    relay = Postal.parse_smtp_relay(url)
    return unless relay[:username] && relay[:password]

    SMTPClient::Server.new(relay[:host], **relay.except(:host))
  rescue ArgumentError
    nil
  end

  def used_today(day = Time.now.utc.to_date)
    usage_day == day ? attempts : 0
  end

  def exhausted?
    daily_limit && used_today >= daily_limit
  end

  def available?
    enabled? && !exhausted? && server.present?
  end

  # Recheck the snapshot under a row lock for every recipient, including when
  # reusing a connection. No network operation runs inside this transaction.
  def reserve_attempt!
    self.class.transaction do
      current = self.class.lock.find_by(id: id)
      next false unless current&.enabled? && current.lock_version == lock_version

      day = Time.now.utc.to_date
      used = current.used_today(day)
      next false if current.daily_limit && used >= current.daily_limit

      # Counter changes must not invalidate open admin forms or SMTP sessions.
      current.update_columns(usage_day: day, attempts: used + 1)
    end
  end

  private

  def check_connection
    errors.add(:connection_key, "cannot be changed") if persisted? && connection_key_changed?
    return unless enabled? && server.nil?

    errors.add(:base, "Configure a valid authenticated SMTP connection before enabling this provider.")
  end

  def normalize_domains
    if all_domains?
      self.domain_list = nil
      return
    end

    names = SMTPRoutingPolicy.parse_list(domain_list.to_s)
    errors.add(:base, "List at least one domain or choose all selected domains.") if names.empty?
    self.domain_list = names.join("\n")
  rescue ArgumentError
    self.domain_list = nil
    errors.add(:base, "Use up to 200 exact domain names without addresses or wildcards.")
  end

end
