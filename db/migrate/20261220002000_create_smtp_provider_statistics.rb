# frozen_string_literal: true

class CreateSMTPProviderStatistics < ActiveRecord::Migration[8.1]

  def change
    create_table :smtp_provider_statistics do |t|
      t.date :day, null: false
      t.bigint :smtp_provider_id, null: false
      t.bigint :accepted, :temporary, :permanent, :uncertain, :backup, :connection_failures, :deferred, null: false, default: 0
      t.index [:day, :smtp_provider_id], unique: true, name: "smtp_provider_daily"
    end
  end

end
