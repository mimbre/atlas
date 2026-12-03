defmodule AtlasFacts.Application do
  @moduledoc false
  use Application

  # The connectors at Facts' edge, by their name under `connectors` in
  # `products/software_factory/environments/<env>.json`.
  @sources %{"github" => AtlasFacts.Connector.GitHub}

  @impl true
  def start(_type, _args) do
    # :httpc reads the trusted CA store on every request, http included; where the system's
    # is unreadable (a sandboxed worker), the bundle on disk becomes it (AtlasFacts.Trust).
    # Without either, requests fail as they would have, each on its own.
    _ = AtlasFacts.Trust.load()

    children =
      if Application.get_env(:atlas_facts, :start, true) do
        data_dir = Application.fetch_env!(:atlas_facts, :data_dir)

        # A rela on a private IPv6 network (Fly): try IPv6 first, IPv4 next.
        if Application.get_env(:atlas_facts, :rela_ipv6),
          do: :ok = :httpc.set_options(ipfamily: :inet6fb4)

        rela_url = Application.fetch_env!(:atlas_facts, :rela_url)

        [
          {AtlasFacts.Server,
           name: AtlasFacts.Server, rela: {AtlasFacts.Rela.Http, rela_url}, data_dir: data_dir},
          # rela's change feed: what others write in rela reaches Facts (ADR-0006).
          {AtlasFacts.Rela.Events, url: rela_url, notify: AtlasFacts.Server}
        ] ++ connectors(data_dir)
      else
        []
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: AtlasFacts.Supervisor)
  end

  # An environment without a connector's settings has no such connector: it does nothing
  # there (d-0003).
  defp connectors(data_dir) do
    for {system, settings} <- Application.get_env(:atlas_facts, :connectors, %{}),
        is_map(settings),
        source = @sources[system] do
      Supervisor.child_spec(
        {AtlasFacts.Connector,
         system: system,
         source: {source, settings},
         every: (settings["every_seconds"] || 300) * 1000,
         data_dir: data_dir},
        id: {AtlasFacts.Connector, system}
      )
    end
  end
end
