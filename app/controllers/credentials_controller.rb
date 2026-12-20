# frozen_string_literal: true

class CredentialsController < ApplicationController

  include WithinOrganization

  before_action { @server = organization.servers.present.find_by_permalink!(params[:server_id]) }
  before_action { params[:id] && @credential = @server.credentials.find_by_uuid!(params[:id]) }

  def index
    @credentials = @server.credentials.order(:name).to_a
    return unless SMTPRoutingScope.visible_to?(current_user, organization)

    @routing = SMTPRoutingScope.where(organization_id: organization.id, server_id: @server.id,
                                      credential_id: @credentials.map(&:id)).index_by(&:credential_id)
  end

  def edit
    return unless SMTPRoutingScope.visible_to?(current_user, organization)

    # The queue and message metadata live in separate databases. Bound the
    # snapshot and read counts only. Never fetch message bodies for this page.
    ids = @server.queued_messages.limit(10_001).pluck(:message_id)
    return if ids.size > 10_000

    @affected = ids.compact.uniq.each_slice(500).sum do |batch|
      @server.message_db.select(:messages, where: { id: batch, credential_id: @credential.id, scope: "outgoing" }, count: true)
    end
  end

  def new
    @credential = @server.credentials.build
  end

  def create
    @credential = @server.credentials.build(params.require(:credential).permit(:type, :name, :key, :hold))
    if @credential.save
      redirect_to_with_json [organization, @server, :credentials]
    else
      render_form_errors "new", @credential
    end
  end

  def update
    if @credential.update(params.require(:credential).permit(:name, :key, :hold))
      redirect_to_with_json [organization, @server, :credentials]
    else
      render_form_errors "edit", @credential
    end
  end

  def destroy
    @credential.destroy
    redirect_to_with_json [organization, @server, :credentials]
  end

end
