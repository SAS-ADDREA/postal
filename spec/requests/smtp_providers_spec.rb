# frozen_string_literal: true

require "rails_helper"

RSpec.describe "SMTP providers", type: :request do
  let(:admin) { create(:user, admin: true) }
  let(:fields) do
    { name: "Primary", connection_key: "FIRST", enabled: "1", priority: "10", daily_limit: "100",
      all_domains: "0", domain_list: "hotmail.fr, Hotmail.FR.\noutlook.com" }
  end

  def sign_in(user)
    post "/login", params: { email_address: user.email_address, password: "passw0rd" }
  end

  before do
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("POSTAL_SMTP_PROVIDER_FIRST", nil).and_return("smtp://demo:FAKESECRET@primary.example.org:587")
  end

  describe "provider statistics" do
    it "only exposes statistics to instance administrators" do
      get statistics_smtp_providers_path
      expect(response.status).to eq(302)
      sign_in(create(:user, admin: false))
      get statistics_smtp_providers_path
      expect(response.status).to eq(403)
    end

    it "renders empty and removed providers without leaking credentials or counting page views" do
      sign_in(admin)
      get statistics_smtp_providers_path
      expect(response.body).to include("No submission results", "No managed providers")
      expect(SMTPProviderStatistic.count).to eq(0)
      post smtp_providers_path, params: { smtp_provider: fields, confirm: "1" }
      id = SMTPProvider.first.id
      SMTPProviderStatistic.record(id, "Sent")
      SMTPProviderStatistic.record(id, "SoftFail", backup: true)
      SMTPProviderStatistic.record(0, :deferred)
      SMTPProviderStatistic.record(id + 1, "HardFail")
      get statistics_smtp_providers_path(days: 7)
      expect(response.status).to eq(200)
      page = Nokogiri::HTML(response.body)
      expect(page.at_css("section table tbody tr td").text.strip).to eq("2")
      expect(page.at_css("details table tbody tr td").text.strip).to eq("3")
      expect(response.body).to include("Primary", "Removed provider ##{id + 1}", "33.3%", "50.0%")
      expect(response.body).not_to match(/FAKESECRET|primary.example.org|smtp:\/\//)
      expect(response.headers["Cache-Control"]).to include("no-store")
      get statistics_smtp_providers_path(days: 7, provider: id)
      expect(response.body).to include("Primary", "50.0%")
      expect(response.body).not_to match(/Removed provider|deferrals? with no provider|33.3%/)
      expect(SMTPProviderStatistic.sum(:accepted)).to eq(1)
      get statistics_smtp_providers_path(provider: "invalid")
      expect(response.status).to eq(404)
    end

    it "limits the requested period to the supported UTC windows including today" do
      sign_in(admin)
      today = Time.now.utc.to_date
      [6, 7, 14, 30, 89, 90].each do |age|
        SMTPProviderStatistic.create!(day: today - age, smtp_provider_id: 42, accepted: 1)
      end
      { "7" => 1, "bad" => 2, "30" => 3, "90" => 5 }.each do |days, count|
        get statistics_smtp_providers_path(days: days)
        expect(response.body).to include("Accepted #{count}")
      end
    end
  end

  it "requires a session and denies non-admin users" do
    get smtp_providers_path
    expect(response).to redirect_to(login_path(return_to: smtp_providers_path))
    sign_in(create(:user, admin: false))
    get smtp_providers_path
    expect(response.status).to eq(403)
    post smtp_providers_path, params: { smtp_provider: fields, confirm: "1" }
    expect(response.status).to eq(403)
    patch smtp_provider_path(1), params: { smtp_provider: fields, confirm: "1" }
    expect(response.status).to eq(403)
    delete smtp_provider_path(1)
    expect(response.status).to eq(403)
    expect(SMTPProvider.count).to eq(0)
  end

  context "with admin access" do
    before { sign_in(admin) }

    it "manages providers without exposing secrets or switching the delivery mode" do
      get new_smtp_provider_path
      expect(response.body).to include("Save provider")
      post smtp_providers_path, params: { smtp_provider: fields.merge(attempts: 50, password: "unsafe"), confirm: "1" }
      expect(response).to redirect_to(smtp_providers_path)
      follow_redirect!
      expect(response.body).to include("primary.example.org", "Managed routing is off", "STARTTLS")
      expect(response.body).not_to match(/FAKESECRET|demo:|smtp:\/\//)
      provider = SMTPProvider.first
      expect(provider.attempts).to eq(0)
      expect(provider.domains).to eq %w[hotmail.fr outlook.com]
      expect(provider.attributes.to_s).not_to match(/FAKESECRET|unsafe/)
      get edit_smtp_provider_path(provider)
      expect(response.body).not_to include("FAKESECRET")
      expect(SMTPRoutingPolicy.current.mode).to eq("inherit")
      patch smtp_provider_path(provider), params: { smtp_provider: fields.merge(enabled: "0"), confirm: "1", revision: "0" }
      expect(provider.reload.enabled?).to be(false)
      patch smtp_provider_path(provider), params: { smtp_provider: fields, confirm: "1", revision: "0" }
      expect(flash[:alert]).to include("changed")
      delete smtp_provider_path(provider), params: { confirm: "1", revision: provider.reload.lock_version }
      expect(SMTPProvider.count).to eq(0)
    end

    it "refuses live or used deletion and ignores quota counter injection" do
      post smtp_providers_path, params: { smtp_provider: fields, confirm: "1" }
      provider = SMTPProvider.first
      delete smtp_provider_path(provider), params: { confirm: "1", revision: "0" }
      expect(provider.reload.reserve_attempt!).to be(true)
      patch smtp_provider_path(provider), params: { smtp_provider: fields.merge(enabled: "0", attempts: "0"), confirm: "1", revision: "0" }
      expect(provider.reload.used_today).to eq(1)
      delete smtp_provider_path(provider), params: { confirm: "1", revision: provider.lock_version }
      expect(SMTPProvider.count).to eq(1)
    end

    it "refuses bad fields, missing connections and unconfirmed changes" do
      post smtp_providers_path, params: { smtp_provider: fields }
      expect(response.status).to eq(422)
      [{ connection_key: "ABSENT" }, { domain_list: "*.test" }, { domain_list: "" },
       { priority: "0" }, { daily_limit: "-1" }, { daily_limit: "invalid" },].each do |change|
        post smtp_providers_path, params: { smtp_provider: fields.merge(change), confirm: "1" }
        expect(response.status).to eq(422)
      end
      expect(SMTPProvider.count).to eq(0)
    end

    it "previews routing by provider and prevents activation of uncovered domains" do
      post smtp_providers_path, params: { smtp_provider: fields, confirm: "1" }
      draft = { mode: "providers", revision: "new", routing_domains: "hotmail.fr", sample_domains: "hotmail.fr, example.org" }
      post preview_smtp_routing_path, params: draft
      expect(response.body).to include("Primary", "Direct MX")
      expect(response.body).not_to include("FAKESECRET")
      expect(SMTPProvider.first.attempts).to eq(0)
      patch smtp_routing_path, params: draft.merge(confirm: "1", routing_domains: "other.example")
      expect(response.status).to eq(422)
      patch smtp_routing_path, params: draft.merge(confirm: "1")
      expect(SMTPRoutingPolicy.current.route_for("Hotmail.fr")).to eq(:provider)
      get smtp_providers_path
      expect(response.body).to include("Managed routing is active")
    end
  end
end
