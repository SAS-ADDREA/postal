# frozen_string_literal: true

class SMTPProviderStatistic < ApplicationRecord

  # No provider owns a deferral. Keep these out of individual provider totals.
  UNASSIGNED = 0
  OUTCOMES = { "Sent" => :accepted, "SoftFail" => :temporary, "HardFail" => :permanent }.freeze
  COUNTERS = [:accepted, :temporary, :permanent, :uncertain, :backup, :connection_failures, :deferred].freeze

  # One atomic increment per completed event. Only fixed column names enter SQL.
  # A failed write after DATA must never change the SMTP result or cause a retry.
  def self.record(provider_id, event, backup: false, organization_id: 0, server_id: 0, credential_id: 0)
    counter = OUTCOMES.fetch(event, event)
    counters = [counter]
    counters << :backup if backup
    increments = COUNTERS.intersection(counters)
    raise ArgumentError if increments.empty?

    attributes = { smtp_provider_id: provider_id, day: Time.now.utc.to_date,
                   organization_id: organization_id, server_id: server_id, credential_id: credential_id }
    updates = increments.map do |field|
      attributes[field] = 1
      "#{field} = #{field} + 1"
    end
    upsert(attributes, on_duplicate: Arel.sql(updates.join(", ")))
  rescue StandardError => e
    Postal.logger.error "SMTP provider statistics unavailable (#{e.class})"
    nil
  end

  # Keep the number of records loaded by the UI independent of the number
  # of credentials. Only the global chart needs a separate row for each day.
  def self.report(daily: false)
    keys = daily ? [:day, :smtp_provider_id] : [:smtp_provider_id]
    sums = COUNTERS.map { |key| arel_table[key].sum.as(key.to_s) }
    group(*keys).select(*keys, *sums)
  end

  def self.totals(rows)
    new(COUNTERS.index_with { |key| rows.sum { |row| row[key] } })
  end

  def attempts
    accepted + temporary + permanent + uncertain
  end

  def acceptance_rate
    100.0 * accepted / attempts if attempts.positive?
  end

end
