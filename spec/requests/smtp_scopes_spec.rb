# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Scoped SMTP routing", type: :request do
  let(:admin) { create(:user, admin: true) }
  let(:member) { create(:user, admin: false) }
  let(:org) { create(:organization) }
  let(:server) { create(:server, organization: org) }
  let(:credential) { create(:credential, server: server) }
  let(:org_path) { organization_smtp_scope_path(org) }
  let(:server_path) { organization_server_smtp_scope_path(org, server) }
  let(:path) { organization_server_credential_smtp_scope_path(org, server, credential) }
  let(:provider) do
    SMTPProvider.create!(name: "Relay Alpha", connection_key: "ALPHA", all_domains: true, enabled: true, updated_by_id: admin.id)
  end
  let(:draft) do
    { access: "restrict", allowed: [provider.id.to_s], revision: "new", daily_limit: "60", sample_domains: "other.example",
      groups: { "0" => { domains: "Outlook.com, hotmail.com", providers: [provider.id.to_s, ""] } } }
  end

  def sign_in(user)
    post "/login", params: { email_address: user.email_address, password: "passw0rd" }
  end

  before do
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("POSTAL_SMTP_PROVIDER_ALPHA", nil).and_return("smtp://demo:fake-private@alpha.invalid:587")
  end

  it "requires login and checks organization, server and credential ownership" do
    get org_path
    expect(response).to redirect_to(login_path(return_to: org_path))
    sign_in(member)
    get path
    expect(response).to have_http_status(:not_found)
    member.organizations << org
    get organization_server_credential_smtp_scope_path(org, server, create(:credential))
    expect(response).to have_http_status(:not_found)
    get organization_server_smtp_scope_path(org, create(:server))
    expect(response).to have_http_status(:not_found)
  end

  it "withholds routing and aggregated data from restricted memberships" do
    member.organizations << org
    org.user_assignment(member).update!(all_servers: false)
    sign_in(member)
    [org_path, server_path, path].each do |url|
      get url
      expect(response.status).to eq(404)
    end
  end

  it "limits members to route checks and scoped statistics" do
    member.organizations << org
    sign_in(member)
    scope = SMTPRoutingScope.for(org, server)
    scope.update!(rules: { "outlook.com" => [provider.id] }, updated_by_id: admin.id)
    data = { day: Time.now.utc.to_date, smtp_provider_id: provider.id, accepted: 5 }
    SMTPProviderStatistic.create!(data.merge(SMTPRoutingScope.owner(org, server, credential)))
    SMTPProviderStatistic.create!(data.merge(SMTPRoutingScope.owner(org, server), accepted: 10))
    SMTPProviderStatistic.create!(data.merge(SMTPRoutingScope.owner(create(:organization)), accepted: 100))
    SMTPProviderStatistic.create!(data.merge(accepted: 1000))
    get path, params: { sample_domains: "outlook.com" }
    expect(response.body).to include("Managed relay", "5 accepted")
    expect(response.body).not_to include("Relay Alpha", "Preview and review", credential.key)
    get org_path
    expect(response.body).to include("15 accepted")
    post "#{path}/preview", params: draft
    expect(response.status).to eq(403)
    patch path, params: draft.merge(confirm: "1")
    expect(response.status).to eq(403)
    expect(SMTPRoutingScope.count).to eq(1)
  end

  context "as global administrator" do
    before { sign_in(admin) }

    it "requires a CSRF token even when the scope change is confirmed" do
      original = SMTPScopesController.allow_forgery_protection
      SMTPScopesController.allow_forgery_protection = true
      expect do
        patch path, params: draft.merge(confirm: "1")
      end.to raise_error(ActionController::InvalidAuthenticityToken)
      expect(SMTPRoutingScope.count).to eq(0)
      get path
      token = Nokogiri::HTML(response.body).at_css('meta[name="csrf-token"]')["content"]
      patch path, params: draft.merge(confirm: "1", authenticity_token: token)
      expect(SMTPRoutingScope.for(org, server, credential).daily_limit).to eq(60)
    ensure
      SMTPScopesController.allow_forgery_protection = original
    end

    it "records the operator separately from the original credential on a manual retry" do
      message = MessageFactory.outgoing(server, credential: credential)
      allow(MessagesController.logger).to receive(:info).and_call_original
      expect(MessagesController.logger).to receive(:info).with(
        "Manual retry actor_id=#{admin.id} server_id=#{server.id} message_id=#{message.id} original_credential_id=#{credential.id}"
      ).and_call_original
      post retry_organization_server_message_path(org, server, message.id)
      expect(message.reload.credential_id).to eq(credential.id)
      expect(message.reload.queued_message).to be_manual
    end

    it "labels inherited credentials and shows only their own queue before deletion" do
      create(:queued_message, message: MessageFactory.outgoing(server, credential: credential))
      create(:queued_message, message: MessageFactory.outgoing(server, credential: create(:credential, server: server)))
      get organization_server_credentials_path(org, server)
      expect(response.body).to include("SMTP routing &amp; statistics · Inherited")
      get edit_organization_server_credential_path(org, server, credential)
      expect(response.body).to include("1 queued message linked")
      SMTPRoutingScope.for(org, server, credential).update!(daily_limit: 3, updated_by_id: admin.id)
      get organization_server_credentials_path(org, server)
      expect(response.body).to include("SMTP routing &amp; statistics · Custom")
    end

    it "renders the native pages and previews only, then saves a confirmed multi-domain rule" do
      [org_path, server_path, path].each do |url|
        get url
        expect(response.status).to eq(200)
        expect(response.body).to include("Preview and review")
      end
      post "#{path}/preview", params: draft
      expect(response.body).to include("Apply routing", "outlook.com", "hotmail.com", "Relay Alpha", "Credential")
      expect(response.body).not_to include(credential.key, "fake-private")
      patch path, params: draft
      expect(response.status).to eq(422)
      expect(SMTPRoutingScope.count).to eq(0)
      patch path, params: draft.merge(confirm: "1", organization_id: 0, updated_by_id: 0)
      expect(response).to redirect_to(path)
      scope = SMTPRoutingScope.for(org, server, credential)
      expect(scope.rules).to eq("outlook.com" => [provider.id], "hotmail.com" => [provider.id])
      expect(scope.daily_limit).to eq(60)
      expect(scope.updated_by_id).to eq(admin.id)
      patch path, params: draft.merge(confirm: "1", daily_limit: "1")
      expect(flash[:alert]).to include("changed")
      expect(scope.reload.daily_limit).to eq(60)
    end

    it "validates provider allocations and allows the administrator to restore inheritance" do
      patch org_path, params: draft.merge(confirm: "1")
      expect(response).to redirect_to(org_path)
      patch server_path, params: draft.merge(confirm: "1", allowed: ["999999"])
      expect(response.status).to eq(422)
      patch server_path, params: draft.merge(confirm: "1")
      expect(response).to redirect_to(server_path)
      scope = SMTPRoutingScope.for(org, server)
      patch server_path, params: { revision: scope.revision, confirm: "1", daily_limit: "", access: "inherit",
                                   groups: { "0" => { remove: "1" } } }
      expect(scope.reload.rules).to eq({})
      expect(scope.allowed_provider_ids).to be_nil
      expect(scope.daily_limit).to be_nil
    end

    it "previews a credential rotation within this server only" do
      other = create(:credential, server: server, name: "Original")
      SMTPRoutingScope.for(org, server, other).update!(daily_limit: 42, updated_by_id: admin.id)
      post "#{path}/preview", params: { copy_from: other.uuid, revision: "new" }
      expect(response.body).to include("Copied from Original", "Daily limit of 42")
      expect(SMTPRoutingScope.count).to eq(1)
      post "#{path}/preview", params: { copy_from: create(:credential).uuid, revision: "new" }
      expect(response.status).to eq(404)
    end

    it "does not allow local edits for SMTP-IP identities" do
      ip = create(:credential, server: server, type: "SMTP-IP", key: "192.0.2.1")
      ip_path = organization_server_credential_smtp_scope_path(org, server, ip)
      get ip_path
      expect(response.body).to include("IP credentials inherit")
      patch ip_path, params: draft.merge(confirm: "1")
      expect(response.status).to eq(403)
    end
  end
end
