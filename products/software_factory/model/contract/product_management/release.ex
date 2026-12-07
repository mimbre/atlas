defmodule Model.ProductManagement.Release do
  @moduledoc "A versioned release of one repository."
  use RelaDSL

  type(:release_trigger,
    values: [:scheduled, :manual],
    labels: [scheduled: "Scheduled", manual: "Manual"]
  )

  type(:release_delivery,
    values: [:deploy, :publish, :upload],
    labels: [deploy: "Deploy", publish: "Publish", upload: "Upload"]
  )

  entity :release,
    label: "Release",
    plural: "releases",
    id_type: :short,
    id_prefix: "REL-",
    description: "A repository version cut from develop, merged into master and delivered." do
    field(:version, :string, required: true, description: "Version within the repository")

    field(:trigger, :release_trigger,
      required: true,
      description: "Scheduled or manually triggered"
    )

    field(:scheduled_at, :datetime, description: "When a scheduled release is due")
    field(:cutoff_at, :datetime, description: "When the develop branch was cut off")
    field(:cutoff_revision, :string, description: "Develop revision included at the cutoff")
    field(:delivery, :release_delivery, description: "How the release is delivered")

    field(:delivery_target, :string,
      description: "Where the release is deployed, published or uploaded"
    )

    primary(:version)
    create(required_relations: [:release_of])
  end

  relation(:release_of,
    label: "release of",
    description: "A release belongs to one repository; a repository has its releases.",
    from: [:release],
    to: [:repository],
    min_outgoing: 1,
    max_outgoing: 1,
    inverse: {:releases, "releases"},
    parent: true
  )
end
