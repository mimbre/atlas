defmodule Model.ProductManagement.Project do
  @moduledoc "A focused effort on one product, initiated by one program."
  use RelaDSL

  type(:maturity,
    values: [:explore, :expand, :extract],
    labels: [explore: "Explore", expand: "Expand", extract: "Extract"]
  )

  entity :project,
    label: "Project",
    plural: "projects",
    id_type: :manual,
    id_prefix: "PJ-",
    description: "A focused goal whose scenes share its maturity." do
    field(:name, :string, required: true, description: "Project name")
    field(:goal, :string, required: true, description: "The focused goal", multiline: true)
    field(:maturity, :maturity, required: true, description: "Maturity inherited by its scenes")
    primary(:name)

    create(
      ask: [:name, :goal, :maturity],
      id: [prefix: "PJ-", digits: 2],
      required_relations: [:initiated_by, :project_of]
    )

    progress(over: :in_project)
    completion(by: :project_accepted_by)

    page(
      state: [:maturity],
      intro: [field: :goal],
      items: [relation: :in_project],
      details: [
        [title: "Project", fields: [:name, :goal, :maturity]],
        [
          title: "Context",
          relations: [:initiated_by, :project_of, :follows_project, :project_accepted_by]
        ]
      ]
    )
  end

  relation(:initiated_by,
    label: "initiated by",
    from: [:project],
    to: [:program],
    min_outgoing: 1,
    max_outgoing: 1,
    inverse: {:initiated_projects, "initiated projects"}
  )

  relation(:project_of,
    label: "project of",
    from: [:project],
    to: [:product],
    min_outgoing: 1,
    max_outgoing: 1,
    inverse: {:projects, "projects"},
    parent: true
  )

  relation(:follows_project,
    label: "follows project",
    from: [:project],
    to: [:project],
    max_outgoing: 1,
    inverse: {:follow_up_projects, "follow-up projects"}
  )

  relation(:project_accepted_by,
    label: "accepted by",
    description: "The person who accepted the project as complete.",
    from: [:project],
    to: [:person],
    max_outgoing: 1,
    inverse: {:accepted_projects, "accepted projects"},
    only_target: [error: "only a person accepts"],
    requires_completed_children: "{key} has {children} open",
    closes_parent: "{parent} is accepted; put this under another {kind}"
  )
end
