# frozen_string_literal: true

config_only = ARGV.delete("--config-only")
require_relative(config_only ? "../config/boot" : "../config/environment")

abort "Usage: bundle exec ruby script/smtp_route.rb [--config-only] DOMAIN [DOMAIN ...]" if ARGV.empty?

policy = config_only ? Postal::SMTPRouting : SMTPRoutingPolicy.current
ARGV.each do |value|
  domain = Postal::SMTPRouting.normalize(value)
  abort "Expected an exact recipient domain" unless domain

  route = policy.route_for(domain, relays: Postal::Config.postal.smtp_relays)
  puts "#{domain} -> #{route}"
end
