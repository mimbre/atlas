defmodule Model.ProductManagement do
  @moduledoc "Programs, products, projects, their scenes and use cases, and repository releases."
  use RelaDSL.Module,
    path: "modules/product_management/schema.yaml",
    concepts: [
      Model.ProductManagement.Program,
      Model.ProductManagement.Product,
      Model.ProductManagement.Project,
      Model.ProductManagement.Repository,
      Model.ProductManagement.Release,
      Model.ProductManagement.Scene,
      Model.ProductManagement.UseCase
    ]

  progress_order(
    order: [:refine, :ready_to_pick_up, :specification, :design, :development, :to_test],
    done_label: "Done",
    to_test: [value: :to_test, label: "To test"]
  )
end
