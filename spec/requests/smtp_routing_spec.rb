# frozen_string_literal: true

require "rails_helper"

RSpec.describe "SMTP routing", type: :request do
  let(:admin) { create(:user, admin: true) }
  let(:settings) { Postal::Config.postal }
  let(:relays) { [Struct.new(:port, :ssl_mode, :password).new(587, "STARTTLS", "fake-secret")] }
  let(:draft) do
    { mode: "selected", revision: "new", routing_domains: "Hotmail.fr., HOTMAIL.fr\noutlook.com",
      sample_domains: "hotmail.fr, business.test" }
  end

  def sign_in(user)
    post "/login", params: { email_address: user.email_address, password: "passw0rd" }
  end

  it "requires a session" do
    get smtp_routing_path
    expect(response).to redirect_to(login_path(return_to: smtp_routing_path))
  end

  it "denies an organization owner without admin privileges" do
    user = create(:user, admin: false)
    create(:organization, owner: user)
    sign_in(user)
    get smtp_routing_path
    expect(response).to have_http_status(:forbidden)
    post preview_smtp_routing_path, params: draft
    expect(response).to have_http_status(:forbidden)
    patch smtp_routing_path, params: draft.merge(confirm: "1"), as: :json
    expect(response).to have_http_status(:forbidden)
    expect(SMTPRoutingPolicy.count).to eq(0)
  end

  context "as an admin" do
    before do
      sign_in(admin)
      allow(settings).to receive(:smtp_relays).and_return(relays)
      allow(settings).to receive(:smtp_relay_domains).and_return([])
    end

    it "displays the effective configuration without credentials or writes" do
      get smtp_routing_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("SMTP routing", "All domains use relays", "Port 587")
      expect(response.body).not_to match(/fake-secret|relay\.example\.test|smtp:\/\//)
      expect(SMTPRoutingPolicy.count).to eq(0)
    end

    it "previews and edits a normalized draft without contacting a server or saving" do
      expect(DNSResolver.local).not_to receive(:mx)
      expect(SMTPClient::Endpoint).not_to receive(:new)
      post preview_smtp_routing_path, params: draft
      expect(response).to have_http_status(:ok)
      page = Nokogiri::HTML(response.body)
      expect(page.css("tbody tr").map { |row| row.css("td").map(&:text) }.flatten.map(&:strip))
        .to eq(["hotmail.fr", "Relay", "Relay", "business.test", "Relay", "Direct MX"])
      expect(response.body).not_to include("fake-secret")
      post preview_smtp_routing_path, params: draft.merge(edit: "1")
      expect(response.body).to include("Preview and review")
      expect(SMTPRoutingPolicy.count).to eq(0)
    end

    it "commits selected domains and switches to direct then back to configuration" do
      patch smtp_routing_path, params: draft.merge(confirm: "1", updated_by_id: 0, smtp_relays: "untrusted")
      expect(response).to redirect_to(smtp_routing_path)
      policy = SMTPRoutingPolicy.current
      expect(policy.updated_by_id).to eq(admin.id)
      expect(policy.domains).to eq %w[hotmail.fr outlook.com]
      expect(policy.route_for("HOTMAIL.fr.")).to eq(:relay)
      expect(policy.route_for("business.test")).to eq(:direct)
      expect(policy.route_for("hotmail.fr", relays: [])).to eq(:unavailable)
      patch smtp_routing_path, params: { mode: "direct", confirm: "1", revision: policy.revision }
      expect(SMTPRoutingPolicy.current.route_for("hotmail.fr")).to eq(:direct)
      expect(policy.route_for("hotmail.fr")).to eq(:relay)
      patch smtp_routing_path, params: { mode: "inherit", confirm: "1", revision: SMTPRoutingPolicy.current.revision }
      expect(SMTPRoutingPolicy.current.route_for("business.test")).to eq(:relay)
      expect(SMTPRoutingPolicy.count).to eq(1)
    end

    it "rejects a stale revision from another administrator" do
      patch smtp_routing_path, params: draft.merge(confirm: "1")
      patch smtp_routing_path, params: draft.merge(mode: "direct", confirm: "1")
      expect(flash[:alert]).to include("changed")
      expect(SMTPRoutingPolicy.current.mode).to eq("selected")
      first = SMTPRoutingPolicy.current
      SMTPRoutingPolicy.current.update!(mode: "direct", domain_list: nil)
      expect { first.update!(mode: "inherit") }.to raise_error(ActiveRecord::StaleObjectError)
    end

    it "rejects an empty selection, invalid inputs, oversized lists and a missing confirmation" do
      ["", "*.test", "smtp://user:trap@example.test", ["test.org"], (["x.test"] * 201).join(",")].each do |invalid|
        patch smtp_routing_path, params: draft.merge(routing_domains: invalid, confirm: "1")
        expect(response.status).to eq(422)
        expect(response.body).not_to include("trap")
      end
      patch smtp_routing_path, params: draft
      expect(response.status).to eq(422)
      patch smtp_routing_path, params: draft.merge(mode: "invalid", confirm: "1")
      expect(response.status).to eq(422)
      expect(SMTPRoutingPolicy.count).to eq(0)
    end

    it "requires a valid CSRF token for a confirmed change" do
      original = SMTPRoutingController.allow_forgery_protection
      SMTPRoutingController.allow_forgery_protection = true
      expect do
        patch smtp_routing_path, params: draft.merge(confirm: "1")
      end.to raise_error(ActionController::InvalidAuthenticityToken)
      expect(SMTPRoutingPolicy.count).to eq(0)
      get smtp_routing_path
      token = Nokogiri::HTML(response.body).at_css('meta[name="csrf-token"]')["content"]
      patch smtp_routing_path, params: draft.merge(confirm: "1", authenticity_token: token)
      expect(SMTPRoutingPolicy.current.mode).to eq("selected")
    ensure
      SMTPRoutingController.allow_forgery_protection = original
    end

    it "warns before inheriting a global relay pool" do
      post preview_smtp_routing_path, params: draft.merge(mode: "inherit")
      expect(response.body).to include("Every domain will use the shared relay pool")
      expect(SMTPRoutingPolicy.count).to eq(0)
    end

    it "allows a preview without a relay but prevents activation" do
      allow(settings).to receive(:smtp_relays).and_return([])
      post preview_smtp_routing_path, params: draft
      expect(response.body).to include("Unavailable", "Configure an SMTP relay")
      expect(response.body).not_to include("Apply routing")
      patch smtp_routing_path, params: draft.merge(confirm: "1")
      expect(response.status).to eq(422)
      expect(SMTPRoutingPolicy.count).to eq(0)
    end
  end
end
