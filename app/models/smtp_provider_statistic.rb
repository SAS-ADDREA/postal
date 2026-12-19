# frozen_string_literal: true

class SMTPProviderStatistic < ApplicationRecord

  # No provider owns a deferral. Keep these out of individual provider totals.
  UNASSIGNED = 0
  OUTCOMES = { "Sent" => :accepted, "SoftFail" => :temporary, "HardFail" => :permanent }.freeze
  COUNTERS = [:accepted, :temporary, :permanent, :uncertain, :backup, :connection_failures, :deferred].freeze

  # One atomic increment per completed event. Only fixed column names enter SQL.
  # A failed write after DATA must never change the SMTP result or cause a retry.
  def self.record(provider_id, event, backup: false)
    counter = OUTCOMES.fetch(event, event)
    counters = [counter]
    counters << :backup if backup
    increments = COUNTERS.intersection(counters)
    raise ArgumentError if increments.empty?

    attributes = { smtp_provider_id: provider_id, day: Time.now.utc.to_date }
    updates = increments.map do |field|
      attributes[field] = 1
      "#{field} = #{field} + 1"
    end
    upsert(attributes, on_duplicate: Arel.sql(updates.join(", ")))
  rescue StandardError => e
    Postal.logger.error "SMTP provider statistics unavailable (#{e.class})"
    nil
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
