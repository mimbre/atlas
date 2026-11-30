# 0007: Elixir folders and files name their responsibility

Status: proposed, 2026-11-30 (Melle, Atlas naming discussion).

## Rules

1. Name files and folders for their responsibility, in `snake_case`.
2. Do not add a folder or filename solely to repeat the enclosing system or layer name; use it when it names the actual responsibility.
3. Keep Elixir module names fully qualified. Paths need not mirror module namespaces.
4. Put supporting modules under a matching `thing/` directory next to `thing.ex`. Do not create an empty directory.
5. Name tests for the responsibility under test and use the `_test.exs` suffix.
6. Preserve paths required by Mix and other tools, including `mix.exs`, `lib/`, `test/` and `test/test_helper.exs`.
7. Apply these rules to new and substantially changed code. Do not rename unrelated files solely to apply them.
8. When moving a file, update explicit path references. Change generated paths at their generator.

## Example

```text
platform/atlas_facts/
  lib/
    server.ex                 # AtlasFacts.Server
    rela.ex                   # AtlasFacts.Rela
    rela/
      http.ex                 # AtlasFacts.Rela.HTTP
  test/
    server_test.exs
```

The system and layer are already visible in the path. Module namespaces still provide global uniqueness.

<sub>Written by an AI agent (omp · openai-codex/gpt-6.1-terra).</sub>
