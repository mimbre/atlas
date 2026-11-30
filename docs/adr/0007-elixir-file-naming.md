# 0007: Elixir folders and files name their responsibility

Status: proposed, 2026-11-30 (Melle, Atlas naming discussion).

## Context

Atlas paths already identify the system and, where applicable, its layer. Repeating the full Elixir module namespace inside those folders makes paths longer without adding responsibility. For example, `platform/atlas_facts/lib/atlas_facts/server.ex` repeats the system already named by `platform/atlas_facts/`.

## Decision

- Within an Atlas system or layer, name source folders for the responsibilities they group, not for the enclosing system or its full Elixir namespace. Keep a folder when it distinguishes a meaningful group, such as `lib/rela/` for the Rela adapter.
- Name each file for its responsibility in snake case: for example, `lib/server.ex`, `lib/rela/http.ex`, and `boundary/generator/lib/resolver.ex`. Elixir module names remain fully qualified, such as `AtlasFacts.Server` and `AtlasFacts.Rela.HTTP`; a file's path need not reproduce the module namespace.
- When a responsibility has a main module and supporting modules, `thing.ex` and `thing/` may sit together: for example, `generator.ex` contains the public generator module and `generator/resolver.ex` its resolver. Do not create a directory when there are no supporting files to group.
- Name tests for the responsibility under test and retain ExUnit's `_test.exs` suffix, for example `test/server_test.exs` for server behavior. Related tests may use responsibility folders such as `test/rela/`.
- Keep required Mix and tool conventions, such as `mix.exs`, `lib/`, `test/` and `test/test_helper.exs`. A filename or folder required by an external tool is not renamed merely to follow this convention.
- Apply this to new or substantially changed code. Existing paths do not require a repository-wide migration; move them when useful and update explicit path references in the same change. Generated files follow their generator's output contract, changed at the source when appropriate.

## Consequences

Paths show the system, layer and responsibility without repeating namespace fragments. Module names still provide global uniqueness. When a system contains more than one distinct responsibility with the same name, group them under meaningful folders rather than relying on an ambiguous filename. A path move must preserve behavior and be checked against build scripts, configuration and tools that refer to the old path.

<sub>Written by an AI agent (omp · openai-codex/gpt-6.1-terra).</sub>
