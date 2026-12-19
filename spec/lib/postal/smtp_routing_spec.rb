# frozen_string_literal: true

require "rails_helper"

RSpec.describe Postal::SMTPRouting do
  def build_config(domains, env = {})
    yaml = YAML.dump("version" => 2, "postal" => { "smtp_relay_domains" => domains })
    sources = [Konfig::Sources::Environment.new(env), Konfig::Sources::YAML.new(yaml)]
    Konfig::Config.build(Postal::ConfigSchema, sources: sources).postal
  end

  it "keeps the previous behaviour without a filter" do
    expect(described_class.route_for("example.org", domains: [], relays: nil)).to eq(:direct)
    expect(described_class.route_for("example.org", domains: [], relays: [:server])).to eq(:relay)
  end

  it "canonicalizes exact DNS names in YAML and at delivery" do
    domains = build_config([" Outlook.COM. ", "bücher.example"]).smtp_relay_domains
    expect(domains).to eq %w[outlook.com xn--bcher-kva.example]
    %w[Outlook.COM. bücher.example xn--bcher-kva.example].each do |domain|
      expect(described_class.route_for(domain, domains: domains, relays: [:server])).to eq(:relay)
    end
  end

  it "takes a comma-separated environment override ahead of YAML" do
    config = build_config(["example.org"], "POSTAL_SMTP_RELAY_DOMAINS" => "outlook.com, HOTMAIL.com")
    expect(config.smtp_relay_domains).to eq %w[outlook.com hotmail.com]
  end

  it "also maps top-level domain lists from legacy files" do
    source = Postal::LegacyConfigSource.new({ "smtp_relay_domains" => ["Hotmail.com"] })
    config = Konfig::Config.build(Postal::ConfigSchema, sources: [source])
    expect(config.postal.smtp_relay_domains).to eq ["hotmail.com"]
  end

  it "rejects malformed entries without echoing them" do
    ["", "*", "*.example.org", "a..org", "a.org..", "-a.org", "a-.org", "a b.org", "a@b.org",
     "smtp://user:secret@relay.test", "#{'a' * 64}.test",].each do |entry|
      expect { build_config(["example.org", entry]) }.to raise_error(ArgumentError, /Invalid SMTP relay domain/) do |e|
        expect(e.full_message).not_to include("secret")
      end
    end
  end

  def override_domains(value)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("POSTAL_SMTP_RELAY_DOMAINS").and_return(value)
    allow(ENV).to receive(:key?).and_call_original
    allow(ENV).to receive(:key?).with("POSTAL_SMTP_RELAY_DOMAINS").and_return(true)
  end

  it "rejects a blank environment override instead of enabling global relaying" do
    override_domains("")
    expect { Postal.initialize_config }.to raise_error(ArgumentError, /Unset POSTAL_SMTP_RELAY_DOMAINS/)
  end

  it "rejects a filter without relays when loading the application" do
    override_domains("outlook.com")
    expect { Postal.initialize_config }.to raise_error(ArgumentError, /require at least one SMTP relay/)
  end
end
