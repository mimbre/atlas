# Generate Facts' separate target only after these composed models have compiled.
models =
  [Model.AtlasEyra] ++
    if(Mix.env() == :prod, do: [], else: [Model.Profiles.Foundation, Model.Profiles.Incident])

directory = Path.expand("../../../../platform/atlas_facts/boundary/targets", __DIR__)

for model <- models do
  Code.ensure_loaded!(model)

  AtlasFactsBoundary.Generator.Resolver.write(
    model.rela_schema(),
    AtlasFactsBoundary.Contract.selection(),
    AtlasFactsBoundary.Contract.target(model),
    directory
  )
end
