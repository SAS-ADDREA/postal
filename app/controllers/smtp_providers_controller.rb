# frozen_string_literal: true

class SMTPProvidersController < ApplicationController

  before_action :require_admin
  before_action :load_provider, only: [:edit, :update, :destroy]
  before_action :check_revision, only: [:update, :destroy]

  rescue_from ActiveRecord::StaleObjectError, with: :stale_provider

  def index
    @policy = SMTPRoutingPolicy.current
    @providers = SMTPProvider.ordered.to_a
  end

  def statistics
    @days = { "7" => 7, "14" => 14, "30" => 30, "90" => 90 }.fetch(params[:days], 14)
    today = Time.now.utc.to_date
    @range = (today - (@days - 1))..today
    rows = SMTPProviderStatistic.where(day: @range).report(daily: true).to_a
    by_provider = rows.group_by(&:smtp_provider_id)
    by_provider.delete(SMTPProviderStatistic::UNASSIGNED)
    @names = SMTPProvider.ordered.pluck(:id, :name).to_h
    by_provider.each_key { |id| @names[id] ||= "Removed provider ##{id}" }
    @comparison = @names.keys.index_with { |id| SMTPProviderStatistic.totals(by_provider.fetch(id, [])) }

    if params[:provider].present?
      @selected_id = @names.keys.find { |id| id.to_s == params[:provider] }
      return head :not_found unless @selected_id

      rows = by_provider.fetch(@selected_id, [])
    end
    @total = SMTPProviderStatistic.totals(rows)
    by_day = rows.group_by(&:day)
    @daily = @range.index_with { |day| SMTPProviderStatistic.totals(by_day.fetch(day, [])) }
    @peak = @daily.values.map(&:attempts).max
  end

  def new
    @provider = SMTPProvider.new
  end

  def edit
    render :new
  end

  def create
    @provider = SMTPProvider.new
    save_provider
  end

  def update
    save_provider
  end

  def destroy
    @provider.with_lock do
      return stale_provider unless params[:revision] == @provider.lock_version.to_s

      unless params[:confirm] == "1" && !@provider.enabled? && @provider.used_today.zero?
        return redirect_to smtp_providers_path, alert: "Only paused providers with no usage today can be removed."
      end

      @provider.destroy!
    end
    redirect_to smtp_providers_path, notice: "Provider removed. The private connection was not changed."
  end

  private

  def require_admin
    response.headers["Cache-Control"] = "no-store"
    head :forbidden unless current_user.admin?
  end

  def load_provider
    @provider = SMTPProvider.find(params[:id])
  end

  def check_revision
    stale_provider unless params[:revision] == @provider.lock_version.to_s
  end

  def stale_provider
    redirect_to smtp_providers_path, alert: "Provider changed in another session. Review the current settings."
  end

  def save_provider
    fields = params.require(:smtp_provider).permit(:name, :connection_key, :priority, :daily_limit, :domain_list, :enabled, :all_domains)
    @provider.assign_attributes(fields)
    @provider.updated_by_id = current_user.id
    if params[:confirm] != "1"
      @provider.errors.add(:base, "Confirm the provider settings before saving.")
    elsif @provider.save
      return redirect_to smtp_providers_path, notice: "Provider saved. Check SMTP routing to review the active delivery mode."
    end

    render :new, status: :unprocessable_entity
  rescue ActiveRecord::RecordNotUnique
    stale_provider
  end

end
