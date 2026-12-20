# frozen_string_literal: true

require "rails_helper"

RSpec.describe SMTPRouteDecision do
  let(:server) { create(:server) }
  let(:organization) { server.organization }
  let(:credential) { create(:credential, server: server) }
  let(:org_scope) { SMTPRoutingScope.for(organization) }
  let(:server_scope) { SMTPRoutingScope.for(organization, server) }
  let(:app_scope) { SMTPRoutingScope.for(organization, server, credential) }
  let(:domain) { "example.org" }
  let(:one) { create_relay("ONE", 1) }
  let(:two) { create_relay("TWO", 2) }

  def create_relay(name, priority)
    allow(ENV).to receive(:fetch).with("POSTAL_SMTP_PROVIDER_#{name}", nil).and_return("smtp://a:b@relay.example:587")
    SMTPProvider.create!(name: name, connection_key: name, enabled: true, priority: priority,
                         all_domains: true, updated_by_id: 1)
  end

  def resolve(name = domain, **options)
    described_class.resolve(organization: organization, server: server, credential: credential,
                            domain: name, **options)
  end

  before do
    allow(ENV).to receive(:fetch).and_call_original
    allow(Postal::Config.postal).to receive(:smtp_relays).and_return([])
  end

  it "inherits the four global modes without requiring allocations or writing scope rows" do
    expect(resolve.route).to eq(:direct)
    policy = SMTPRoutingPolicy.create!(id: 1, mode: "direct", updated_by_id: 1)
    allow(Postal::Config.postal).to receive(:smtp_relays).and_return([:relay])
    expect(resolve.route).to eq(:direct)
    policy.update!(mode: "selected", domain_list: domain)
    expect(resolve.route).to eq(:relay)
    expect(resolve("elsewhere.test").route).to eq(:direct)
    one
    policy.update!(mode: "providers")
    expect(resolve.candidates).to eq([one])
    expect(SMTPRoutingScope.count).to eq(0)
  end

  it "composes exact domain exceptions and restores the parent by removing a rule" do
    org_scope.update!(updated_by_id: 1, rules: { "EXAMPLE.org." => [one.id, two.id], "other.test" => [two.id] })
    server_scope.update!(updated_by_id: 1, rules: { domain => [two.id, one.id] })
    app_scope.update!(updated_by_id: 1, rules: { domain => [one.id] })
    expect(resolve("EXAMPLE.ORG.")).to have_attributes(source: "Credential", candidates: [one])
    expect(resolve("other.test")).to have_attributes(source: "Organization", candidates: [two])
    expect(resolve("sub.example.org").route).to eq(:direct)
    app_scope.update!(rules: {})
    expect(resolve).to have_attributes(source: "Server", candidates: [two, one])
    server_scope.update!(rules: {})
    expect(resolve).to have_attributes(source: "Organization", candidates: [one, two])
    org_scope.update!(rules: {})
    expect(resolve).to have_attributes(source: "Global", route: :direct)
  end

  it "rejects cross-server identities, unassigned providers and duplicate domains" do
    other = create(:credential)
    expect { resolve(credential: other) }.to raise_error(ArgumentError)
    org_scope.update!(updated_by_id: 1, allowed_provider_ids: [one.id])
    expect(server_scope.update(updated_by_id: 1, allowed_provider_ids: [two.id])).to be(false)
    expect(app_scope.update(updated_by_id: 1, rules: { domain => [two.id] })).to be(false)
    expect(app_scope.update(rules: { domain => [one.id], "EXAMPLE.ORG." => [one.id] })).to be(false)
    expect(SMTPRoutingScope.allowed_providers(organization, server, credential)).to eq([one])
  end

  it "treats an empty allocation as deny-all including after reload, without implicit fallback" do
    org_scope.update!(updated_by_id: 1, rules: { domain => [one.id] })
    server_scope.update!(updated_by_id: 1, allowed_provider_ids: [])
    expect(server_scope.reload.allowed_provider_ids).to eq([])
    expect(resolve).to have_attributes(route: :unavailable, managed?: true, candidates: [])
    server_scope.update!(allowed_provider_ids: nil)
    expect(resolve.route).to eq(:provider)
  end

  it "keeps the original selection mandatory if a parent removes its grant" do
    org_scope.update!(updated_by_id: 1, allowed_provider_ids: [one.id, two.id])
    app_scope.update!(updated_by_id: 1, rules: { domain => [one.id] })
    stale = resolve
    org_scope.update!(allowed_provider_ids: [two.id])
    expect(stale.reserve!(one)).to be(false)
    expect(resolve.route).to eq(:unavailable)
    expect(one.reload.attempts).to eq(0)
  end

  it "previews a rule without allocating a slot or saving changes" do
    app_scope.assign_attributes(updated_by_id: 1, rules: { domain => [one.id] })
    preview = resolve(draft: app_scope)
    expect(preview.candidates).to eq([one])
    expect(preview.reserve!(one)).to be(false)
    expect(resolve.route).to eq(:direct)
    expect(one.reload.attempts).to eq(0)
  end

  it "checks the entire hierarchy atomically and resets counters at UTC midnight" do
    Timecop.freeze(Time.utc(2026, 12, 19, 23, 59)) do
      org_scope.update!(updated_by_id: 1, daily_limit: 3, rules: { domain => [one.id, two.id] })
      server_scope.update!(updated_by_id: 1, daily_limit: 2)
      app_scope.update!(updated_by_id: 1, daily_limit: 1)
      plan = resolve
      expect(plan.reserve!(one)).to be(true)
      expect(plan.reserve!(two)).to be(false)
      expect(resolve.route).to eq(:unavailable)
      expect([one, org_scope, server_scope, app_scope].map { |row| row.reload.used_today }).to eq([1, 1, 1, 1])
      expect(two.reload.used_today).to eq(0)
      expect(resolve(credential: nil).reserve!(two)).to be(true)
      expect(resolve(credential: nil).route).to eq(:unavailable)
    end
    Timecop.freeze(Time.utc(2026, 12, 20)) do
      expect(resolve.reserve!(one)).to be(true)
      expect([one, org_scope, server_scope, app_scope].map { |row| row.reload.used_today }).to eq([1, 1, 1, 1])
    end
  end

  it "keeps legacy, unassigned and credential-specific counts separate" do
    SMTPProviderStatistic.record(one.id, "Sent")
    resolve.record(one.id, "Sent", backup: true)
    resolve(credential: nil).record(one.id, "SoftFail")
    resolve.record(0, :deferred)
    expect(SMTPProviderStatistic.count).to eq(4)
    rows = SMTPProviderStatistic.where(organization_id: organization.id, server_id: server.id, credential_id: credential.id)
    expect(SMTPProviderStatistic.totals(rows)).to have_attributes(accepted: 1, backup: 1, deferred: 1, temporary: 0)
  end
end
