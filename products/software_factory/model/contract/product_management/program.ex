defmodule Model.ProductManagement.Program do
  @moduledoc "A purpose that initiates projects independently of products."
  use RelaDSL

  entity :program,
    label: "Program",
    plural: "programs",
    id_type: :manual,
    id_prefix: "PG-",
    description: "An investment purpose that initiates projects." do
    field(:name, :string, required: true, description: "Program name")
    field(:purpose, :string, description: "Why the program invests", multiline: true)
    primary(:name)
    create(ask: [:name, :purpose], id: [prefix: "PG-", digits: 2])
  end
end
