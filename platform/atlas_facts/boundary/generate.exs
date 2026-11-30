models = System.argv()
if models == [], do: raise("give at least one composed model")

directory = Path.join(__DIR__, "targets")

for name <- models do
  model = Module.concat([name])
  Code.ensure_loaded!(model)

  AtlasFacts.Boundary.Generator.generate(
    model.rela_schema(),
    AtlasFacts.Boundary.Contract.selection(),
    AtlasFacts.Boundary.Contract.target(model),
    directory
  )
end
