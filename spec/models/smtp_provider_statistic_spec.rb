# frozen_string_literal: true

require "rails_helper"

RSpec.describe SMTPProviderStatistic do
  it "increments a single daily row per provider and separates backup usage from outcomes" do
    Timecop.freeze(Time.utc(2026, 12, 19, 23, 59, 59)) do
      described_class.record(5, "Sent")
      described_class.record(5, "Sent", backup: true)
      described_class.record(5, "SoftFail")
      described_class.record(5, "HardFail")
      described_class.record(5, :uncertain)
      described_class.record(5, :connection_failures)
      described_class.record(6, "Sent")
    end
    Timecop.freeze(Time.utc(2026, 12, 20)) { described_class.record(5, "Sent") }
    expect(described_class.count).to eq(3)
    day = described_class.find_by!(smtp_provider_id: 5, day: Date.new(2026, 12, 19))
    expect(day).to have_attributes(attempts: 5, accepted: 2, temporary: 1, permanent: 1, backup: 1,
                                   uncertain: 1, connection_failures: 1, acceptance_rate: 40.0)
    expect(described_class.totals(described_class.all)).to have_attributes(attempts: 7, accepted: 4)
    expect(described_class.totals([]).acceptance_rate).to be_nil
  end
end
