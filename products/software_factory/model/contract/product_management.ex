defmodule Model.ProductManagement do
  @moduledoc "Programs, products, projects and repository releases."
  use RelaDSL.Module,
    path: "modules/product_management/schema.yaml",
    concepts: [
      Model.ProductManagement.Program,
      Model.ProductManagement.Product,
      Model.ProductManagement.Project,
      Model.ProductManagement.Repository,
      Model.ProductManagement.Release
    ]
end
