defmodule Model.ProductManagement.Repository do
  @moduledoc "A product's repository and its release configuration."
  use RelaDSL

  entity :repository,
    label: "Repository",
    plural: "repositories",
    id_type: :short,
    id_prefix: "REPO-",
    description: "A repository belonging to one product; its releases have their own versions." do
    field(:name, :string, required: true, description: "Repository name")
    field(:url, :string, description: "Repository location")
    field(:release_schedule, :string, description: "When releases are scheduled, if applicable")
    primary(:name)
    create(required_relations: [:repository_of])
  end

  relation(:repository_of,
    label: "repository of",
    description: "A repository belongs to one product; a product has its repositories.",
    from: [:repository],
    to: [:product],
    min_outgoing: 1,
    max_outgoing: 1,
    inverse: {:repositories, "repositories"},
    parent: true
  )
end
