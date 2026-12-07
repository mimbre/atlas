defmodule Model.ProductManagement.Product do
  @moduledoc "A product and its enduring purpose."
  use RelaDSL

  entity :product,
    label: "Product",
    plural: "products",
    id_type: :manual,
    id_prefix: "PD-",
    description: "A product developed for its users, independent of programs." do
    field(:name, :string, required: true, description: "Product name")
    field(:purpose, :string, description: "Who it serves and why", multiline: true)
    primary(:name)
    create(ask: [:name, :purpose], id: [prefix: "PD-", digits: 2])
  end
end
