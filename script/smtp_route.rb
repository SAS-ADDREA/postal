# frozen_string_literal: true

require_relative "../config/boot"

abort "Usage: bundle exec ruby script/smtp_route.rb DOMAIN [DOMAIN ...]" if ARGV.empty?

ARGV.each do |value|
  domain = Postal::SMTPRouting.normalize(value)
  abort "Expected an exact recipient domain" unless domain

  route = Postal::SMTPRouting.route_for(domain, relays: Postal::Config.postal.smtp_relays)
  puts "#{domain} -> #{route}"
end
