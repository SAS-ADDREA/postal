# frozen_string_literal: true

class SMTPScopesController < ApplicationController

  include WithinOrganization

  before_action :load_scope
  before_action :require_editor, except: :show
  before_action :load_statistics, except: :update

  rescue_from ActiveRecord::StaleObjectError, ActiveRecord::RecordNotUnique, with: :stale_scope
  rescue_from ActiveRecord::RecordNotFound do
    head :not_found
  end

  def show
    @proposal = @scope
    @samples = SMTPRoutingPolicy.parse_list(params.fetch(:sample_domains, ""), limit: 10)
    @samples = @scope.rules.keys.first(10) if @samples.empty?
  rescue ArgumentError
    invalid_form
  end

  def preview
    return unless read_draft

    @review = @proposal.valid? && params[:edit].blank?
    render :show
  end

  def update
    return unless read_draft

    @proposal.errors.add(:base, "Confirm the proposed settings first.") unless params[:confirm] == "1"
    if @proposal.errors.empty? && @proposal.save
      redirect_to @path, notice: "SMTP routing saved."
    else
      load_statistics
      render :show, status: :unprocessable_entity
    end
  end

  private

  def load_scope
    response.headers["Cache-Control"] = "no-store"
    return head :not_found unless SMTPRoutingScope.visible_to?(current_user, organization)

    path = request.path_parameters
    @server = organization.servers.present.find_by_permalink!(path[:server_id]) if path[:server_id]
    @credential = @server.credentials.find_by_uuid!(path[:credential_id]) if path[:credential_id]
    @path = polymorphic_path([organization, @server, @credential, :smtp_scope].compact)
    @scope = SMTPRoutingScope.for(organization, @server, @credential)
    @editable = current_user.admin? && @credential&.type != "SMTP-IP"
    if @editable
      @providers = SMTPRoutingScope.allowed_providers(organization, @server, @credential)
      @copies = @server.credentials.where.not(id: @credential.id).where(type: %w[SMTP API]).order(:name) if @credential
    end
  end

  def require_editor
    head :forbidden unless @editable
  end

  def load_statistics
    @days = { "7" => 7, "30" => 30, "90" => 90 }.fetch(params[:days], 14)
    today = Time.now.utc.to_date
    rows = SMTPProviderStatistic.where(organization_id: organization.id, day: (today - @days + 1)..today)
    rows = rows.where(server_id: @server.id) if @server
    rows = rows.where(credential_id: @credential.id) if @credential
    rows = rows.report.to_a
    @total = SMTPProviderStatistic.totals(rows)
    @by_provider = rows.group_by(&:smtp_provider_id).except(SMTPProviderStatistic::UNASSIGNED)
    names = SMTPProvider.where(id: @by_provider.keys)
    names = names.where(id: SMTPRoutingScope.for(organization).allowed_provider_ids || []) unless current_user.admin?
    @names = names.pluck(:id, :name).to_h
  end

  def read_draft
    return stale_scope if @scope.revision != params[:revision]

    @proposal = SMTPRoutingScope.for(organization, @server, @credential)
    return stale_scope if @proposal.revision != @scope.revision

    @proposal.updated_by_id = current_user.id
    @samples = SMTPRoutingPolicy.parse_list(params.fetch(:sample_domains, ""), limit: 10)
    if params[:copy_from].present? && action_name == "preview" && @credential
      source = @copies.find_by_uuid!(params[:copy_from])
      copy = SMTPRoutingScope.for(organization, @server, source)
      @proposal.assign_attributes(copy.slice(:rules, :allowed_provider_ids, :daily_limit))
      @copied_from = source.name
    else
      raise ArgumentError unless %w[inherit restrict].include?(params[:access])
      raise ArgumentError unless params[:daily_limit].is_a?(String) && params[:daily_limit].match?(/\A\d{0,10}\z/)

      @proposal.daily_limit = params[:daily_limit].presence
      @proposal.allowed_provider_ids = params[:access] == "restrict" ? provider_ids(params[:allowed] || []) : nil
      @proposal.rules = parse_rules
    end
    @samples = (@samples + @proposal.rules.keys + @scope.rules.keys).uniq.first(10)
    true
  rescue ArgumentError
    invalid_form
  end

  def provider_ids(values)
    raise ArgumentError unless values.is_a?(Array) && values.all? { |id| id.is_a?(String) && id.match?(/\A\d*\z/) }

    ids = values.reject(&:empty?).map(&:to_i)
    raise ArgumentError unless ids.uniq == ids && (ids - @providers.map(&:id)).empty?

    ids
  end

  def parse_rules
    groups = params[:groups]
    raise ArgumentError unless groups.is_a?(ActionController::Parameters)

    rules = {}
    groups.each_value do |group|
      raise ArgumentError unless group.is_a?(ActionController::Parameters)
      next if group[:remove] == "1"

      domains = SMTPRoutingPolicy.parse_list(group[:domains])
      ids = provider_ids(group.fetch(:providers, []))
      next if domains.empty? && ids.empty?

      raise ArgumentError if domains.empty? || ids.empty? || domains.intersect?(rules.keys)

      domains.each { |domain| rules[domain] = ids }
    end
    raise ArgumentError if rules.size > SMTPRoutingPolicy::LIMIT

    rules
  end

  def stale_scope
    redirect_to @path, alert: "Routing changed in another session. Review the current settings."
    false
  end

  def invalid_form
    @proposal = @scope
    @samples = []
    @error = "Check your limit and domain lists. Use each domain once and select distinct, permitted providers in order. The saved settings are shown below."
    load_statistics if action_name == "update"
    render :show, status: :unprocessable_entity
    false
  end

end
