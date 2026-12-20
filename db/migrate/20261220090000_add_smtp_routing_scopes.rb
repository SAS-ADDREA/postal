# frozen_string_literal: true

class AddSMTPRoutingScopes < ActiveRecord::Migration[8.1]

  def up
    create_table :smtp_routing_scopes do |t|
      t.integer :organization_id, null: false
      t.integer :server_id, :credential_id, default: 0, null: false
      t.text :allowed_provider_ids
      t.text :rules, size: :medium
      t.integer :daily_limit
      t.date :usage_day
      t.bigint :attempts, default: 0, null: false
      t.integer :updated_by_id, null: false
      t.integer :lock_version, default: 0, null: false
      t.timestamps
      t.index [:organization_id, :server_id, :credential_id], unique: true, name: "smtp_scope_owner"
    end

    # Zero belongs to the historical, unattributed bucket. A nullable column
    # would permit duplicate rows in the MariaDB unique index.
    change_table :smtp_provider_statistics, bulk: true do |t|
      t.integer :organization_id, :server_id, :credential_id, default: 0, null: false
      t.remove_index name: "smtp_provider_daily"
      t.index [:day, :smtp_provider_id, :organization_id, :server_id, :credential_id], unique: true, name: "smtp_scope_daily"
      t.index [:organization_id, :server_id, :credential_id, :day], name: "smtp_scope_report"
    end
  end

  def down
    # Never silently collapse customer statistics or discard a mandatory rule.
    if connection.select_value("SELECT 1 FROM smtp_routing_scopes LIMIT 1") ||
       connection.select_value("SELECT 1 FROM smtp_provider_statistics WHERE organization_id <> 0 LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Scoped data exists. Restore the backup or retain the expanded schema."
    end

    change_table :smtp_provider_statistics, bulk: true do |t|
      t.remove_index name: "smtp_scope_report"
      t.remove_index name: "smtp_scope_daily"
      t.remove :organization_id, :server_id, :credential_id
      t.index [:day, :smtp_provider_id], unique: true, name: "smtp_provider_daily"
    end
    drop_table :smtp_routing_scopes
  end

end
