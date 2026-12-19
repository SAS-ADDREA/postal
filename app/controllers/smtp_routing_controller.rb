# frozen_string_literal: true

class SMTPRoutingController < ApplicationController

  before_action :require_admin
  before_action :load_policy

  def show
    @proposal = @active.dup
    @samples = []
  end

  def preview
    return unless read_proposal

    @review = params[:edit].blank?
    render :show
  end

  def update
    return unless read_proposal

    if params[:confirm] != "1" || !@proposal.valid?
      @error = @proposal.errors.full_messages.first || "Confirm the change before applying it."
      return render :show, status: :unprocessable_entity
    end

    @active.update!(mode: @proposal.mode, domain_list: @proposal.domain_list, updated_by_id: current_user.id)
    redirect_to smtp_routing_path, notice: "SMTP routing saved. New delivery sessions will use these rules."
  rescue ActiveRecord::StaleObjectError, ActiveRecord::RecordNotUnique
    stale_policy
  end

  private

  def require_admin
    head :forbidden unless current_user.admin?
  end

  def load_policy
    response.headers["Cache-Control"] = "no-store"
    @active = SMTPRoutingPolicy.current
    @relays = Postal::Config.postal.smtp_relays
  end

  def read_proposal
    return stale_policy unless params[:revision] == @active.revision

    @proposal = @active.dup
    @samples = []
    mode = params[:mode]
    raise ArgumentError unless SMTPRoutingPolicy::MODES.include?(mode)

    @proposal.mode = mode
    @proposal.domain_list = nil
    if %w[selected providers].include?(mode)
      names = SMTPRoutingPolicy.parse_list(params.fetch(:routing_domains, ""))
      raise ArgumentError if names.empty?

      @proposal.domain_list = names.join("\n")
    end
    @samples = SMTPRoutingPolicy.parse_list(params.fetch(:sample_domains, ""), limit: 10)
    true
  rescue ArgumentError
    @error = "Use exact domains only. Select 1–200 domains for relay delivery and up to 10 for preview. Check for addresses or wildcards."
    render :show, status: :unprocessable_entity
    false
  end

  def stale_policy
    redirect_to smtp_routing_path, alert: "Routing changed in another session. Review the current rules and try again."
    false
  end

end
