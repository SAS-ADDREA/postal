# frozen_string_literal: true

class SMTPRoutingPolicy < ApplicationRecord

  MODES = %w[inherit selected direct].freeze
  LIMIT = 200

  validates :mode, inclusion: { in: MODES }
  validate :check_selected_domains, if: -> { mode == "selected" }

  # A fixed primary key also serializes concurrent first saves. Never insert
  # anything just to display the page or deliver a message.
  def self.current
    uncached { find_by(id: 1) } || new(id: 1)
  end

  def self.parse_list(value, limit: LIMIT)
    raise ArgumentError unless value.is_a?(String) && value.bytesize <= 60_000

    names = value.split(/[,\r\n]/).map(&:strip).reject(&:empty?)
    raise ArgumentError if names.size > limit

    names.map { |name| Postal::SMTPRouting.parse_domain(name) }.uniq
  end

  def revision
    persisted? ? lock_version.to_s : "new"
  end

  def domains
    case mode
    when "inherit" then Postal::Config.postal.smtp_relay_domains
    when "selected" then domain_list.to_s.split("\n")
    else []
    end
  end

  def route_for(domain, relays: Postal::Config.postal.smtp_relays)
    return :direct if mode == "direct"
    return :unavailable unless MODES.include?(mode)

    names = domains
    return :unavailable if mode == "selected" && names.empty?

    Postal::SMTPRouting.route_for(domain, relays: relays, domains: names)
  end

  private

  def check_selected_domains
    errors.add(:base, "Enter at least one recipient domain.") if domains.empty?
    return unless Postal::Config.postal.smtp_relays.empty?

    errors.add(:base, "Configure an SMTP relay before applying selected domains.")
  end

end
