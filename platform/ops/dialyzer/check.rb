# frozen_string_literal: true

require 'digest'
require 'open3'

ENV['MIX_ENV'] = 'dev'
$stdout.sync = true

root = File.expand_path('../../..', __dir__)
tool = __dir__
cache = File.join(ENV.fetch('XDG_CACHE_HOME', File.join(Dir.home, '.cache')), 'atlas', 'dialyzer',
                  Digest::SHA256.hexdigest(File.realpath(root)))
Dir.chdir(root) do
  files, status = Open3.capture2('git', 'ls-files', '-z', '--', 'mix.exs', '**/mix.exs')
  abort 'dialyzer: cannot list Mix projects' unless status.success?

  projects = files.split("\0").map { |file| File.dirname(file) }
  # These apps are analyzed together through the software factory umbrella.
  umbrella_apps = %w[atlas_bus atlas_code atlas_control atlas_facts atlas_flow atlas_gates atlas_learn atlas_runtime]
  projects.reject! { |path| umbrella_apps.any? { |app| path == "platform/#{app}" } || path == 'platform/ops/dialyzer' }
  # Credo's dependency-only Mix project has no application BEAMs to analyze.
  if Dir.glob(File.join(root, 'tools/credo/lib/**/*.ex')).empty?
    projects.delete('tools/credo')
  end
  abort 'dialyzer: no Mix projects found' if projects.empty?
  unless ARGV.empty?
    unknown = ARGV - projects
    abort "dialyzer: unknown or non-analyzable projects: #{unknown.join(', ')}" unless unknown.empty?
    projects &= ARGV
  end
  version, status = Open3.capture2e('elixir', '-e', <<~ELIXIR)
    release = Path.join([List.to_string(:code.root_dir()), "releases", System.otp_release(), "OTP_VERSION"])
    IO.write(Enum.join([System.version(), System.build_info().otp_release, String.trim(File.read!(release))], " "))
  ELIXIR
  unless status.success? && version == '1.18.6 27 27.3.4.20'
    abort "dialyzer: requires Elixir 1.18.6 compiled with OTP 27 and OTP 27.3.4.20; got #{version.strip}"
  end


  def run(*command, dir:)
    puts "+ (cd #{dir} && #{command.join(' ')})"
    system(*command, chdir: dir)
  end

  ENV['MIX_BUILD_PATH'] = File.join(cache, 'tool')
  abort 'dialyzer: tool dependencies failed' unless run('mix', 'deps.get', '--check-locked', dir: tool) &&
                                                   run('mix', 'compile', dir: tool)
  paths = Dir.glob(File.join(ENV.fetch('MIX_BUILD_PATH'), 'lib', '*', 'ebin'))
  abort 'dialyzer: tool build has no BEAM paths' if paths.empty?

  # Compile without loading runtime.exs, then restore the paths Mix prunes.
  # Shared lockfiles do not make these independent projects umbrella children.
  invoke = <<~ELIXIR
    Mix.start()
    paths = :code.get_path()
    Code.compile_file("mix.exs")
    Mix.Task.run("loadconfig")
    Mix.Task.run("compile")
    :code.add_paths(paths)
    Code.prepend_paths(System.argv())
    config = Mix.Project.config()[:dialyzer] || []
    children = if Mix.Project.umbrella?(), do: Enum.map(Mix.Dep.Umbrella.loaded(), & &1.app), else: []
    compile_deps = Mix.Dep.cached() |> Enum.map(& &1.app) |> Kernel.--(children)
    config = config |> Keyword.put(:no_umbrella, true) |> Keyword.update(:plt_add_apps, [:mix | compile_deps], &Enum.uniq([:mix | compile_deps ++ &1]))
    Mix.ProjectStack.merge_config(dialyzer: config)
    Mix.Task.run("dialyzer", ["--force-check"])
  ELIXIR

  failed = []
  projects.each do |project|
    ENV['MIX_BUILD_PATH'] = File.join(cache, project)
    abort "dialyzer: dependency setup failed for #{project}" unless run('mix', 'deps.get', '--check-locked', dir: project)
    next if run('elixir', '-e', invoke, '--', *paths, dir: project)

    # Dialyxir uses status 2 for findings and 1 for errors.
    abort "dialyzer: could not analyze #{project}" unless $?&.exitstatus == 2
    failed << project
  end
  abort "dialyzer: failed projects: #{failed.join(', ')}" unless failed.empty?
end
