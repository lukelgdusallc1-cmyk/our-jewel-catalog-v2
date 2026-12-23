class AddSpecificationsToSupplierProducts < ActiveRecord::Migration[8.1]
  def change
    add_column :supplier_products,
               :specifications,
               :jsonb,
               default: {},
               null: false
  end
end
