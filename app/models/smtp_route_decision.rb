# frozen_string_literal: true

# Read-only resolution shared by preview and workers. A rule selects a list
# for one exact envelope domain. Every ancestor can narrow that list.
class SMTPRouteDecision

  attr_reader :route, :source, :candidates, :primary_provider_id, :identity

  def self.resolve(organization:, domain:, server: nil, credential: nil, draft: nil)
    owner = SMTPRoutingScope.owner(organization, server, credential)
    raise ArgumentError, "Mismatched draft" if draft && !owner.all? { |column, value| draft[column] == value }

    SMTPRoutingScope.uncached do
      scopes = SMTPRoutingScope.chain(owner).to_a
      scopes.reject! { |scope| scope.credential_id.positive? } if credential&.type == "SMTP-IP"
      if draft
        scopes.reject! { |scope| owner.all? { |column, value| scope[column] == value } }
        scopes << draft
      end
      new(owner, scopes, Postal::SMTPRouting.normalize(domain), draft)
    end
  end

  def initialize(owner, scopes, domain, draft)
    @owner = owner.freeze
    @scopes = scopes
    @preview = !draft.nil? || owner[:server_id].zero?
    global = SMTPRoutingPolicy.current
    @revision = global.revision
    @versions = versions(scopes)
    @source = "Global"
    @managed = false
    @candidates = []
    @route = domain ? select_route(domain, global) : :unavailable
    @candidates.freeze
    @identity = [owner, domain, @revision, @versions, route, primary_provider_id, versions(candidates)].freeze
  end

  def hash
    identity.hash
  end

  def eql?(other)
    other.is_a?(self.class) && identity == other.identity
  end

  def managed?
    @managed
  end

  # Reserve in a fixed order. A policy edit, credential revocation or a
  # concurrent reservation of the last available slot invalidates the plan.
  def reserve!(provider)
    return false if @preview || !candidates.include?(provider)

    SMTPProvider.transaction do
      current = SMTPProvider.lock.find_by(id: provider.id)
      next false unless current&.enabled? && current.lock_version == provider.lock_version
      next false unless (SMTPRoutingPolicy.lock("LOCK IN SHARE MODE").find_by(id: 1)&.revision || "new") == @revision

      rows = SMTPRoutingScope.chain(@owner).lock.to_a
      next false unless versions(rows) == @versions
      next false if @owner[:credential_id].positive? &&
                    !Credential.select(:id).lock.where(id: @owner[:credential_id], server_id: @owner[:server_id]).first

      counters = [current, *rows]
      day = Time.now.utc.to_date
      next false if counters.any? { |row| row.daily_limit && row.used_today(day) >= row.daily_limit }

      counters.each do |row|
        unless row.update_columns(usage_day: day, attempts: row.used_today(day) + 1)
          raise ActiveRecord::StaleObjectError.new(row, "reserve")
        end
      end
      true
    end
  end

  def record(provider_id, event, backup: false)
    SMTPProviderStatistic.record(provider_id, event, backup: backup, **@owner)
  end

  private

  def versions(rows)
    rows.map { |row| [row.id, row.lock_version].freeze }.freeze
  end

  def select_route(domain, global)
    matching = @scopes.select { |scope| scope.rules.key?(domain) }
    if matching.empty? && !(global.mode == "providers" && global.domains.include?(domain))
      return global.route_for(domain)
    end

    @managed = true
    @source = matching.last.level if matching.any?
    providers = SMTPRoutingScope.filter_providers(@scopes).select { |p| p.enabled? && p.covers?(domain) }
    if matching.any?
      by_id = providers.index_by(&:id)
      order = matching.last.rules.fetch(domain)
      matching.each { |scope| order = order & scope.rules.fetch(domain) }
      providers = order.filter_map { |id| by_id[id] }
    end
    @primary_provider_id = providers.first&.id
    @candidates = providers.select(&:available?) unless @scopes.any?(&:exhausted?)
    @candidates.empty? ? :unavailable : :provider
  end

end
