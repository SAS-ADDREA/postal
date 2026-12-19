# frozen_string_literal: true

require "rails_helper"
require "konfig/sources/yaml"

module Postal

  RSpec.describe ConfigSchema do
    def build_config(smtp_relays)
      yaml = YAML.dump("postal" => { "smtp_relays" => smtp_relays })
      Konfig::Config.build(described_class, sources: [Konfig::Sources::YAML.new(yaml)])
    end

    describe "postal.smtp_relays" do
      it "parses the comma-separated environment variable" do
        source = Konfig::Sources::Environment.new({ "POSTAL_SMTP_RELAYS" => "smtp://user:a%2Cb@relay.example.org:587,smtp://backup.example.org:25" })
        relays = Konfig::Config.build(described_class, sources: [source]).postal.smtp_relays
        expect(relays.map(&:host)).to eq %w[relay.example.org backup.example.org]
        expect(relays.first.password).to eq "a,b"
      end

      it "preserves literal plus signs and decodes once" do
        relay = build_config(["smtp://a+b:p+%252B@relay.example.com:587"]).postal.smtp_relays.first
        expect(relay).to have_attributes(username: "a+b", password: "p+%2B")
      end

      it "accepts both spellings of STARTTLS" do
        %w[STARTTLS STARTLS].each do |mode|
          relay = build_config(["smtp://relay.example.com?ssl_mode=#{mode}"]).postal.smtp_relays.first
          expect(relay.ssl_mode).to eq "STARTTLS"
        end
      end

      it "rejects invalid URLs and incomplete or unsafe credentials without exposing userinfo" do
        %w[secret@host :secret@host secret:@host u:secret%0A@host u:secret@host:65536
           u:secret@host?ssl_mode=None u:secret@host?ssl_mode=invalid u:secret@host?ssl_mode=TLS&ssl_mode=None
           u:secret%XX@host u:secret@].each do |value|
          expect { build_config(["smtp://#{value}"]) }.to raise_error(ArgumentError) do |error|
            expect(error.full_message).not_to include("secret")
          end
        end
      end

      it "parses relay URLs without credentials" do
        config = build_config(["smtp://relay.example.com:465?ssl_mode=TLS"])

        expect(config.postal.smtp_relays).to eq [
          { "host" => "relay.example.com", "port" => 465, "ssl_mode" => "TLS" },
        ]
      end

      it "parses relay URLs with credentials" do
        config = build_config(["smtp://relay-user:relay-pass@relay.example.com:465?ssl_mode=TLS"])

        expect(config.postal.smtp_relays).to eq [
          { "host" => "relay.example.com", "port" => 465, "ssl_mode" => "TLS", "username" => "relay-user", "password" => "relay-pass" },
        ]
      end

      it "decodes percent-encoded relay credentials" do
        config = build_config(["smtp://relay%40user:pa%24%24%3Aword@relay.example.com:465?ssl_mode=TLS"])

        expect(config.postal.smtp_relays).to eq [
          { "host" => "relay.example.com", "port" => 465, "ssl_mode" => "TLS", "username" => "relay@user", "password" => "pa$$:word" },
        ]
      end
    end
  end

end
