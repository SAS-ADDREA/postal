# frozen_string_literal: true

class SMTPRoutingPolicy < ApplicationRecord

  MODES = %w[inherit selected providers direct].freeze
  LIMIT = 200

  validates :mode, inclusion: { in: MODES }
  validate :check_selected_domains, if: -> { %w[selected providers].include?(mode) }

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
    when "selected", "providers" then domain_list.to_s.split("\n")
    else []
    end
  end

  def matching_providers(domain)
    name = Postal::SMTPRouting.normalize(domain)
    return [] unless mode == "providers" && name && domains.include?(name)

    providers.select { |provider| provider.covers?(name) }
  end

  def provider_candidates(domain)
    matching_providers(domain).select(&:available?)
  end

  def route_for(domain, relays: Postal::Config.postal.smtp_relays)
    return :direct if mode == "direct"
    return :unavailable unless MODES.include?(mode)

    names = domains
    if mode == "providers"
      name = Postal::SMTPRouting.normalize(domain)
      return :unavailable if names.empty? || !name
      return :direct unless names.include?(name)

      return provider_candidates(name).empty? ? :unavailable : :provider
    end
    return :unavailable if mode == "selected" && names.empty?

    Postal::SMTPRouting.route_for(domain, relays: relays, domains: names)
  end

  private

  def providers
    @providers ||= SMTPProvider.uncached { SMTPProvider.ordered.where(enabled: true).to_a }
  end

  def check_selected_domains
    errors.add(:base, "Enter at least one recipient domain.") if domains.empty?
    if mode == "providers"
      configured = providers.select { |provider| provider.server.present? }
      if domains.any? { |domain| configured.none? { |provider| provider.covers?(domain) } }
        errors.add(:base, "Each selected domain needs an enabled provider with a configured connection.")
      end
      return
    end
    return unless Postal::Config.postal.smtp_relays.empty?

    errors.add(:base, "Configure an SMTP relay before applying selected domains.")
  end

end
