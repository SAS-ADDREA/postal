# frozen_string_literal: true

class CreateSMTPRoutingPolicies < ActiveRecord::Migration[8.1]

  def change
    create_table :smtp_routing_policies do |t|
      t.string :mode, null: false, default: "inherit"
      t.text :domain_list
      t.integer :lock_version, null: false, default: 0
      t.integer :updated_by_id, null: false
      t.timestamps
    end
  end

end
