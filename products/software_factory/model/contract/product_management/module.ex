defmodule Model.ProductManagement do
  @moduledoc "Programs, products, projects and repository releases."
  use RelaDSL.Module,
    path: "modules/product_management/schema.yaml",
    concepts: [Model.Program, Model.Product, Model.Project, Model.Repository, Model.Release]
end
