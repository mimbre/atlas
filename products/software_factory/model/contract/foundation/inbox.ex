defmodule Model.Inbox do
  @moduledoc "Private occurrence and per-person read evidence for the work inbox."
  use RelaDSL

  entity :inbox_occurrence,
    label: "Inbox occurrence",
    plural: "inbox_occurrences",
    id_type: :manual,
    description: "Private inbox membership occurrence, maintained by Facts." do
    field(:environment, :string, required: true)
    field(:scope, :string, required: true)
    field(:subject_kind, :string, required: true)
    field(:subject_key, :string, required: true)
    field(:person, :string)
    field(:started_at, :datetime, required: true)
    field(:origin, :string, required: true)
    field(:active, :boolean, required: true)
    field(:closed_at, :datetime)
    top(false)
    by_hand(false)
  end

  entity :inbox_receipt,
    label: "Inbox receipt",
    plural: "inbox_receipts",
    id_type: :manual,
    description: "Private per-person evidence that an occurrence was read, maintained by Facts." do
    field(:environment, :string, required: true)
    field(:person, :string, required: true)
    field(:occurrence, :string, required: true)
    field(:read_at, :datetime, required: true)
    top(false)
    by_hand(false)
  end
end
