# frozen_string_literal: true

class CreateSMTPProviders < ActiveRecord::Migration[8.1]

  def change
    create_table :smtp_providers do |t|
      t.string :name, null: false, limit: 80
      t.string :connection_key, null: false, limit: 40
      t.integer :priority, null: false, default: 10
      t.boolean :enabled, null: false, default: false
      t.boolean :all_domains, null: false, default: false
      t.text :domain_list
      t.integer :daily_limit
      t.date :usage_day
      t.bigint :attempts, null: false, default: 0
      t.integer :lock_version, null: false, default: 0
      t.integer :updated_by_id, null: false
      t.timestamps
    end
    add_index :smtp_providers, :connection_key, unique: true
    add_index :smtp_providers, :name, unique: true
  end

end
