defmodule AtlasFacts.Boundary.GeneratorTest do
  use ExUnit.Case, async: true

  alias AtlasFacts.Boundary.{Contract, Generator}

  @moduletag :tmp_dir

  test "names targets for their model", %{tmp_dir: dir} do
    Generator.generate(
      AtlasFacts.Workshop.rela_schema(),
      Contract.target(AtlasFacts.Workshop),
      dir
    )

    assert File.read!(Path.join(dir, "atlas_facts_workshop.ex")) =~
             "defmodule AtlasFacts.Boundary.Targets.AtlasFacts.Workshop"
  end
end
