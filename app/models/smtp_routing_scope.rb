# frozen_string_literal: true

# A missing row inherits everything. A nil allocation inherits the parent's
# allocation, whereas [] deliberately permits no managed providers.
class SMTPRoutingScope < ApplicationRecord

  serialize :allowed_provider_ids, coder: JSON
  serialize :rules, coder: JSON, type: Hash
  validates :organization_id, :updated_by_id, numericality: { only_integer: true, greater_than: 0 }
  validates :daily_limit, numericality: { only_integer: true, in: 1..1_000_000_000 }, allow_nil: true
  validate :check_policy
  attr_readonly :organization_id, :server_id, :credential_id

  # Postal stores an all_servers flag but no per-server grants in this schema.
  def self.visible_to?(user, organization)
    user.admin? || organization.user_assignment(user)&.all_servers?
  end

  def self.owner(organization, server = nil, credential = nil)
    raise ArgumentError, "Invalid organization" unless organization&.persisted?
    raise ArgumentError, "Invalid server" if server && (!server.persisted? || server.organization_id != organization.id)
    if credential && (!server || !credential.persisted? || credential.server_id != server.id)
      raise ArgumentError, "Invalid credential"
    end

    { organization_id: organization.id, server_id: server&.id || 0, credential_id: credential&.id || 0 }
  end

  def self.for(organization, server = nil, credential = nil)
    find_or_initialize_by(owner(organization, server, credential))
  end

  def self.chain(key)
    org = where(organization_id: key.fetch(:organization_id))
    org.where(server_id: 0, credential_id: 0)
       .or(org.where(server_id: key.fetch(:server_id), credential_id: [0, key.fetch(:credential_id)]))
       .order(:server_id, :credential_id)
  end

  def self.allowed_providers(organization, server = nil, credential = nil)
    key = owner(organization, server, credential)
    ancestors = chain(key).where.not(key).to_a
    filter_providers(ancestors)
  end

  def self.filter_providers(scopes)
    scopes.reduce(SMTPProvider.ordered.to_a) do |providers, scope|
      ids = scope.allowed_provider_ids
      ids.nil? ? providers : providers.select { |provider| ids.include?(provider.id) }
    end
  end

  def revision
    persisted? ? lock_version.to_s : "new"
  end

  def used_today(day = Time.now.utc.to_date)
    usage_day == day ? attempts : 0
  end

  def exhausted?
    daily_limit && used_today >= daily_limit
  end

  def level
    return "Credential" if credential_id.positive?

    server_id.positive? ? "Server" : "Organization"
  end

  private

  def check_policy
    organization = Organization.present.find_by(id: organization_id)
    server = organization&.servers&.present&.find_by(id: server_id) unless server_id == 0
    credential = server&.credentials&.find_by(id: credential_id) unless credential_id == 0
    unless organization && (server_id == 0 || server) &&
           (credential_id == 0 || (credential && credential.type != "SMTP-IP"))
      return errors.add(:base, "Invalid SMTP scope or unsupported credential.")
    end

    key = self.class.owner(organization, server, credential)
    parents = self.class.chain(key).where.not(key).to_a
    providers = self.class.filter_providers(parents).index_by(&:id)
    unless allowed_provider_ids.nil?
      unless permitted_ids?(allowed_provider_ids, providers.keys)
        return errors.add(:base, "Select only providers allocated by the parent.")
      end
      providers.slice!(*allowed_provider_ids)
    end

    return errors.add(:base, "Too many routing rules.") if rules.size > SMTPRoutingPolicy::LIMIT

    normalized = {}
    rules.each do |name, ids|
      domain = Postal::SMTPRouting.normalize(name)
      if !domain || normalized.key?(domain)
        return errors.add(:base, "Specify each exact destination domain once.")
      end
      allowed = providers.keys
      parents.each { |parent| allowed &= parent.rules.fetch(domain, allowed) }
      unless permitted_ids?(ids, allowed) && ids.any? && ids.all? { |id| providers[id].covers?(domain) }
        return errors.add(:base, "Each rule needs an ordered list of permitted providers covering its domain.")
      end
      normalized[domain] = ids
    end
    self.rules = normalized
  end

  def permitted_ids?(ids, allowed)
    ids.is_a?(Array) && ids.uniq == ids && (ids - allowed).empty?
  end

end
