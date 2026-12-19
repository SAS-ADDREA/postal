# frozen_string_literal: true

require "domain_name"

module Postal
  module SMTPRouting

    LABEL = /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/

    # Use the same DNS encoding for configuration and envelope recipients.
    # Never include rejected values (possibly a relay URL) in diagnostics.
    def self.normalize(value)
      name = value.to_s
      return unless name.valid_encoding? && !name.match?(/[[:cntrl:]]/)

      name = DomainName::Punycode.encode_hostname(name.strip.downcase.delete_suffix("."))
      labels = name.split(".", -1)
      return unless name.bytesize <= 253 && labels.size >= 2 && labels.all? { |label| LABEL.match?(label) }

      name
    rescue ArgumentError, RangeError, EncodingError
      nil
    end

    def self.parse_domain(value)
      normalize(value) || raise(ArgumentError, "Invalid SMTP relay domain. Use an exact domain name.")
    end

    # Without a filter, preserve Postal's global relay behaviour. A selected
    # route with an empty relay pool must never become a direct delivery.
    def self.route_for(domain, relays:, domains: Config.postal.smtp_relay_domains)
      available = relays && !relays.empty?
      return available ? :relay : :direct if domains.empty?

      name = normalize(domain)
      return :unavailable unless name
      return :direct unless domains.include?(name)

      available ? :relay : :unavailable
    end

  end
end
