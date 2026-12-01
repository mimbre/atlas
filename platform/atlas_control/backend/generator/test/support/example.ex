defmodule AtlasControl.Backend.Example do
  @moduledoc false
  # A neutral contract for the generator's tests: none of Atlas's blocks.
  use AtlasControl.Backend.Schema

  version "1.0.0"

  defmodel :link do
    field :label, :string, required: true, intent: :label
    field :to, :string, required: true
  end

  # A message of its own, and a map: what a path-less endpoint takes.
  defmodel :greeting do
    field :name, :string, required: true
    field :tags, {:map, :string}
  end

  defblock :card do
    field :title, :string, required: true, intent: :title
    field :count, :integer
    field :links, {:list, :link}
  end

  defblock :note do
    field :text, :string, required: true, intent: :body, syntax: :markdown
    field :done, :boolean
  end

  defmarkup :group do
    field :title, :string, required: true
  end

  defmarkup :tint do
    field :shade, :string
  end

  # Written in an order that is not the one they match in: a literal wins.
  defpage :card, "/cards/:id"
  defpage :new_card, "/cards/new"
  defpage :home, "/"

  defendpoint :save_card, "/cards/:id",
    call: :submit,
    takes: :values,
    replies: [saved: :view_model, refused: :view_model]

  defendpoint :greet, call: :greet, takes: :greeting, replies: [hi: :greeting, page: :view_model]
end

defmodule AtlasControl.Backend.Example.Server do
  @moduledoc false
  use AtlasControl.Backend.Targets.Server, contract: AtlasControl.Backend.Example
end

defmodule AtlasControl.Backend.Example.Client do
  @moduledoc false
  use AtlasControl.Backend.Targets.Client, contract: AtlasControl.Backend.Example
end
