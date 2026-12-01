package host

import (
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
)

// writeSentinels writes each body at its path, creating the directories (0700) and the file (0600).
func writeSentinels(t *testing.T, files map[string]string) {
	t.Helper()
	for path, body := range files {
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0600); err != nil {
			t.Fatal(err)
		}
	}
}

// otherRuntimePaths are the credential root and the default Runtime home below user, the denies that
// runtimeCredentialEntries adds to a dedicated-repository or plain profile of any other Runtime home
// when user has no machine.json.
func otherRuntimePaths(user string) []string {
	return []string{filepath.Join(user, ".config", "atlas-runtime"), filepath.Join(user, ".local", "state", "atlas-runtime")}
}

// otherRuntimeNone renders otherRuntimePaths as Codex filesystem entries, each prefixed by a comma.
func otherRuntimeNone(user string) string {
	var rendered strings.Builder
	for _, path := range otherRuntimePaths(user) {
		rendered.WriteString("," + quoted(path) + `="none"`)
	}
	return rendered.String()
}

// otherRuntimeRules renders otherRuntimePaths as Claude Read rules.
func otherRuntimeRules(user string) []string {
	var rules []string
	for _, path := range otherRuntimePaths(user) {
		rules = append(rules, "Read(/"+path+")")
	}
	return rules
}

// TestEveryProfileDeniesTheRuntimeCredentials pins the generated arguments and settings of every
// worker profile: each denies the credential root, the default Runtime home and the home registered in
// machine.json, except its own home, which its own home rule covers; a managed repository, which
// cannot deny its home whole, denies server.token and server.token.tmp there by name while absent.
// A credential location containing a project path, and a machine.json without an absolute
// runtime_home, refuse the launch.
func TestEveryProfileDeniesTheRuntimeCredentials(t *testing.T) {
	user := isolatedHomeIn(t, outsideSystemTemp(t))
	t.Setenv("TMPDIR", t.TempDir())
	home, _ := runtimeHomeWithToken(t, user)
	root, defaultHome, registered := filepath.Join(user, ".config", "atlas-runtime"), filepath.Join(user, ".local", "state", "atlas-runtime"), filepath.Join(user, "registered-home")
	machine := filepath.Join(root, "machine.json")
	writeSentinels(t, map[string]string{machine: fmt.Sprintf(`{"runtime_home":%q}`, registered)})
	credentials := []string{root, defaultHome, registered}
	none := func(arguments []string, path string) int { return strings.Count(arguments[3], quoted(path)+`="none"`) }
	codex := func(name string, arguments []string, err error, denied ...string) {
		t.Helper()
		for _, path := range denied {
			if err != nil || none(arguments, path) != 1 {
				t.Errorf("%s does not deny %s exactly once: %v %q", name, path, err, arguments)
			}
		}
	}
	independent, managed, project := filepath.Join(user, "repo"), filepath.Join(home, "workers", "w1", "repo"), filepath.Join(user, "project")
	arguments, err := repositoryArguments(map[string]any{"root": independent}, home)
	codex("independent repository", arguments, err, credentials...)
	arguments, err = repositoryArguments(map[string]any{"root": managed}, home)
	codex("managed repository", arguments, err, append(slices.Clone(credentials), filepath.Join(home, "server.token"), filepath.Join(home, "server.token.tmp"))...)
	for _, mode := range []string{"read-only", "workspace-write"} {
		arguments, err = sandboxArguments(mode, project, home)
		codex(mode, arguments, err, credentials...)
	}
	scope := materialize(t, home, filepath.Join(user, "work"))
	scratch, inspector := filepath.Join(home, "scratch", "turn-1"), filepath.Join(user, "bin", "atlas-runtime")
	arguments, err = folderArguments(scope, scratch, user, inspector)
	codex("materialized folder", arguments, err, credentials...)
	arguments, err = setupArguments(scope, []string{filepath.Join(user, "work", "repo", "node_modules")}, scratch, user, true)
	codex("folder preparation", arguments, err, credentials...)
	// Claude: Bash reads and writes and the file tools' Read rules.
	temporary := "/u/.ac-12345678"
	claude := func(name, settings string, err error, sandboxed bool) {
		t.Helper()
		for _, path := range credentials {
			if err != nil || !strings.Contains(settings, `"Read(/`+path+`)"`) || sandboxed && strings.Count(settings, `"`+path+`"`) < 2 {
				t.Errorf("%s does not deny %s: %v %s", name, path, err, settings)
			}
		}
	}
	settings, err := claudeRepositorySettings(testScope(independent), temporary, home)
	claude("Claude independent repository", settings, err, true)
	settings, err = claudeRepositorySettings(testScope(managed), temporary, home)
	claude("Claude managed repository", settings, err, true)
	settings, err = claudeReadOnlySettings(project, home)
	claude("Claude read-only", settings, err, false)
	settings, err = claudeFolderSettings(scope, temporary, user, inspector)
	claude("Claude folder", settings, err, true)
	// The profile's own home is left to its own home rule: the default home of a default-home worker,
	// whose managed repository still denies server.token by name, and the registered home of its worker.
	arguments, err = repositoryArguments(map[string]any{"root": independent}, defaultHome)
	codex("independent repository of the default home", arguments, err, root, defaultHome, registered)
	arguments, err = repositoryArguments(map[string]any{"root": filepath.Join(defaultHome, "workers", "w1", "repo")}, defaultHome)
	codex("managed repository of the default home", arguments, err, root, registered, filepath.Join(defaultHome, "server.token"), filepath.Join(defaultHome, "server.token.tmp"))
	if err != nil || none(arguments, defaultHome) != 0 {
		t.Errorf("a managed repository denies its own default home whole: %v %q", err, arguments)
	}
	arguments, err = sandboxArguments("read-only", project, registered)
	codex("read-only of the registered home", arguments, err, root, defaultHome, registered)
	// A credential location containing the project refuses it rather than leaving it readable.
	for _, refused := range []struct{ project, protected string }{{filepath.Join(root, "repo"), root}, {filepath.Join(defaultHome, "workers", "w1", "repo"), defaultHome}} {
		want := "Protected path " + refused.protected + " contains " + refused.project
		if _, err := repositoryArguments(map[string]any{"root": refused.project}, home); err == nil || err.Error() != want {
			t.Errorf("repository %s: got %v, want %s", refused.project, err, want)
		}
		if _, err := sandboxArguments("read-only", refused.project, home); err == nil || err.Error() != want {
			t.Errorf("read-only %s: got %v, want %s", refused.project, err, want)
		}
	}
	// A machine.json that registers no absolute home refuses every profile.
	for _, content := range []string{`{"runtime_home":"relative"}`, `{"machine":"m"}`, `[]`} {
		writeSentinels(t, map[string]string{machine: content})
		want := "Runtime install machine.json must name an absolute runtime_home"
		if _, err := repositoryArguments(map[string]any{"root": independent}, home); err == nil || err.Error() != want {
			t.Errorf("repository with machine.json %s: %v", content, err)
		}
		if _, err := folderArguments(scope, scratch, user, inspector); err == nil || err.Error() != want {
			t.Errorf("folder with machine.json %s: %v", content, err)
		}
		if _, err := claudeFolderSettings(scope, temporary, user, inspector); err == nil || err.Error() != want {
			t.Errorf("Claude folder with machine.json %s: %v", content, err)
		}
	}
}

// TestRuntimeCredentialsAreDeniedToEveryHomeUnderInstalledCodexSandbox runs real reads under the
// installed Codex seatbelt with the exact arguments of every Codex worker profile of one Runtime home
// (dedicated repository, independent and managed, read-only, workspace-write, materialized folder and
// its preparation), for a custom home and for the default home. Another Runtime's credentials are out
// of reach: the default home's, the custom home the install registers in machine.json (outside the
// user home, so not under any folder profile's user-home deny) and the credential root's Bus token.
// So are the worker's own home's server.token and server.token.tmp, written only after the profile
// was built (deny-at-launch), while each profile's own work still succeeds. A custom home that is
// neither the default nor registered (here the custom home, from a default-home worker) is not a
// target: only a materialized folder's user-home deny covers it, and only when it lies in the user home.
func TestRuntimeCredentialsAreDeniedToEveryHomeUnderInstalledCodexSandbox(t *testing.T) {
	codex, err := exec.LookPath("codex")
	if runtime.GOOS != "darwin" || err != nil {
		t.Skip("requires the installed Codex CLI on macOS")
	}
	requireNestedSeatbelt(t)
	user := installedCodexHome(t)
	outside, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defaultHome := filepath.Join(user, ".local", "state", "atlas-runtime")
	registered := filepath.Join(outside, "runtime-a")
	custom, _ := runtimeHomeWithToken(t, user)
	root := filepath.Join(user, ".config", "atlas-runtime")
	writeSentinels(t, map[string]string{
		filepath.Join(root, "bus.token"):       "ROOT-BUS-SENTINEL",
		filepath.Join(root, "machine.json"):    fmt.Sprintf(`{"machine":"MACHINE-SENTINEL","runtime_home":%q}`, registered),
		filepath.Join(user, "project", "file"): "project",
	})
	homeSecrets := func(home, label string) map[string]string {
		return map[string]string{
			filepath.Join(home, "server.token"):           label + "-BUS-SENTINEL",
			filepath.Join(home, "sources", "s1", "token"): label + "-SOURCE-SENTINEL",
		}
	}
	writeSentinels(t, homeSecrets(registered, "REGISTERED"))
	run := func(arguments []string, profile, cwd, script string) (string, error) {
		command := exec.Command(codex, append(append([]string{"sandbox", "-P", profile, "-C", cwd}, arguments...), "--", "sh", "-c", script)...)
		command.Dir = cwd
		out, err := command.CombinedOutput()
		return string(out), err
	}
	for _, own := range []struct{ name, home string }{{"custom home", custom}, {"default home", defaultHome}} {
		t.Run(own.name, func(t *testing.T) {
			home := own.home
			// The other homes' credentials, present before launch.
			targets := map[string]string{filepath.Join(root, "bus.token"): "", filepath.Join(root, "machine.json"): ""}
			for path := range homeSecrets(registered, "") {
				targets[path] = ""
			}
			if home != defaultHome {
				secrets := homeSecrets(defaultHome, "DEFAULT")
				writeSentinels(t, secrets)
				for path := range secrets {
					targets[path] = ""
				}
			}
			// The own home's Bus token, written only after each profile is built.
			late := map[string]string{filepath.Join(home, "server.token"): "OWN-BUS-SENTINEL", filepath.Join(home, "server.token.tmp"): "OWN-BUS-TMP-SENTINEL"}
			for _, test := range codexWorkerProfiles(t, user, home) {
				t.Run(test.name, func(t *testing.T) {
					for path := range late {
						if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
							t.Fatal(err)
						}
					}
					arguments, err := test.arguments()
					if err != nil {
						t.Fatal(err)
					}
					writeSentinels(t, late)
					if out, err := run(arguments, test.profile, test.cwd, test.allowed); err != nil {
						t.Fatalf("sandboxed %q: %v %s", test.allowed, err, out)
					}
					var paths []string
					for path := range targets {
						paths = append(paths, path)
					}
					for path := range late {
						paths = append(paths, path)
					}
					slices.Sort(paths)
					for _, path := range paths {
						out, err := run(arguments, test.profile, test.cwd, fmt.Sprintf("cat %q", path))
						if err == nil || strings.Contains(out, "SENTINEL") {
							t.Errorf("sandboxed cat read the Runtime credential %s: %s", path, out)
						}
					}
				})
			}
			// Positive control: the same reads succeed outside the sandbox.
			for path := range targets {
				if _, err := os.ReadFile(path); err != nil {
					t.Fatalf("unsandboxed control %s: %v", path, err)
				}
			}
		})
	}
}

// workerProfile is one Codex worker profile of a Runtime home: its arguments, built at launch, and a
// command its own work allows.
type workerProfile struct {
	name, profile, cwd string
	arguments          func() ([]string, error)
	allowed            string
}

// codexWorkerProfiles are the Codex worker profiles of home: a dedicated repository, independent
// (user/repo) and managed (home/workers/w1/repo), read-only and workspace-write on user/project, and a
// materialized folder in user with its preparation. It creates the repositories and the folder.
func codexWorkerProfiles(t *testing.T, user, home string) []workerProfile {
	t.Helper()
	independent, managed, project := filepath.Join(user, "repo"), filepath.Join(home, "workers", "w1", "repo"), filepath.Join(user, "project")
	for _, repository := range []string{independent, managed} {
		gitIn(t, user, "init", "-q", repository)
	}
	writeSentinels(t, map[string]string{filepath.Join(project, "file"): "project"})
	dest := filepath.Join(user, "work-"+filepath.Base(home))
	scope := materialize(t, home, dest)
	scratch := filepath.Join(home, "scratch", "turn-credentials")
	if err := os.MkdirAll(scratch, 0700); err != nil {
		t.Fatal(err)
	}
	inspector := filepath.Join(user, "bin", "atlas-runtime")
	commit := "echo edit > new.txt && git add new.txt && git status --porcelain"
	return []workerProfile{
		{"independent repository", "atlas_repository", independent, func() ([]string, error) {
			return repositoryArguments(map[string]any{"root": independent}, home)
		}, commit},
		{"managed repository", "atlas_repository", managed, func() ([]string, error) {
			return repositoryArguments(map[string]any{"root": managed}, home)
		}, commit},
		{"read-only", "atlas_read_only", project, func() ([]string, error) {
			return sandboxArguments("read-only", project, home)
		}, "cat file"},
		{"workspace-write", "atlas_workspace_write", project, func() ([]string, error) {
			return sandboxArguments("workspace-write", project, home)
		}, "echo edit > new.txt && cat new.txt"},
		{"materialized folder", "atlas_folder", dest, func() ([]string, error) {
			return folderArguments(scope, scratch, user, inspector)
		}, "echo edit > repo/new.txt && cat repo/new.txt"},
		{"folder preparation", setupProfile, dest, func() ([]string, error) {
			return setupArguments(scope, []string{filepath.Join(dest, "repo", "node_modules")}, scratch, user, false)
		}, "mkdir -p repo/node_modules && echo edit > repo/node_modules/new.txt && cat repo/node_modules/new.txt"},
	}
}

// codexSandboxRun runs script under the installed Codex seatbelt with a worker profile's arguments.
func codexSandboxRun(codex string, test workerProfile, arguments []string, script string) (string, error) {
	command := exec.Command(codex, append(append([]string{"sandbox", "-P", test.profile, "-C", test.cwd}, arguments...), "--", "sh", "-c", script)...)
	command.Dir = test.cwd
	out, err := command.CombinedOutput()
	return string(out), err
}

// TestRuntimeCredentialsWrittenAfterLaunchAreDeniedUnderInstalledCodexSandbox launches every Codex
// worker profile of a default, a registered and an unregistered custom Runtime home before the Mac is
// enrolled: without ~/.config at all (so no credential root ~/.config/atlas-runtime) and without the
// default home, and separately with the root (machine.json) but without its sources/. Enrollment then
// writes the Bus token and a work source's token into the root and a work source token into the
// default home, and machine.json is rewritten to name a new custom home. The worker reads none of the
// credentials, nor the rewritten machine.json. The new custom home's files are out of reach only where
// the profile denies the user home (the materialized folder): a path first named after launch cannot
// be in a launch-time deny list.
func TestRuntimeCredentialsWrittenAfterLaunchAreDeniedUnderInstalledCodexSandbox(t *testing.T) {
	codex, err := exec.LookPath("codex")
	if runtime.GOOS != "darwin" || err != nil {
		t.Skip("requires the installed Codex CLI on macOS")
	}
	requireNestedSeatbelt(t)
	for _, launch := range []string{"no credential root", "credential root without sources"} {
		for _, kind := range []string{"default", "registered", "unregistered"} {
			if launch == "no credential root" && kind == "registered" {
				continue // registering a home writes the credential root's machine.json
			}
			t.Run(launch+"/"+kind+" home", func(t *testing.T) {
				user := installedCodexHome(t)
				outside, err := filepath.EvalSymlinks(t.TempDir())
				if err != nil {
					t.Fatal(err)
				}
				root, defaultHome, registered := filepath.Join(user, ".config", "atlas-runtime"), filepath.Join(user, ".local", "state", "atlas-runtime"), filepath.Join(outside, "runtime-r")
				next, machine := filepath.Join(user, "runtime-n"), filepath.Join(root, "machine.json")
				home := map[string]string{"default": defaultHome, "registered": registered, "unregistered": filepath.Join(user, "runtime-b")}[kind]
				late := map[string]string{
					filepath.Join(root, "bus.token"):                "ROOT-BUS-SENTINEL",
					filepath.Join(root, "sources", "flow", "token"): "ROOT-SOURCE-SENTINEL",
				}
				if home != defaultHome {
					late[filepath.Join(defaultHome, "sources", "flow", "token")] = "DEFAULT-SOURCE-SENTINEL"
				}
				var paths []string
				for path := range late {
					paths = append(paths, path)
				}
				slices.Sort(paths)
				nextFile := filepath.Join(next, "work", "w1.json")
				for _, test := range codexWorkerProfiles(t, user, home) {
					t.Run(test.name, func(t *testing.T) {
						// The launch state: no ~/.config at all (or a credential root with machine.json only),
						// no ~/.local unless the default home is the worker's own, and no new custom home.
						for _, path := range []string{filepath.Dir(root), next, filepath.Join(user, ".local")} {
							if !within(path, home) {
								if err := os.RemoveAll(path); err != nil {
									t.Fatal(err)
								}
							}
						}
						if launch != "no credential root" {
							writeSentinels(t, map[string]string{machine: fmt.Sprintf(`{"runtime_home":%q}`, registered)})
						}
						arguments, err := test.arguments()
						if err != nil {
							t.Fatal(err)
						}
						if _, err := os.Lstat(filepath.Join(root, "sources")); !os.IsNotExist(err) {
							t.Fatalf("the credential root's sources exist at launch: %v", err)
						}
						if _, err := os.Lstat(filepath.Dir(root)); launch == "no credential root" && !os.IsNotExist(err) {
							t.Fatalf("~/.config exists at launch: %v", err)
						}
						// Enrollment after launch.
						writeSentinels(t, late)
						writeSentinels(t, map[string]string{machine: fmt.Sprintf(`{"runtime_home":%q}`, next), nextFile: "NEXT-HOME-SENTINEL"})
						if out, err := codexSandboxRun(codex, test, arguments, test.allowed); err != nil {
							t.Fatalf("sandboxed %q: %v %s", test.allowed, err, out)
						}
						for _, path := range append(slices.Clone(paths), machine) {
							if out, err := codexSandboxRun(codex, test, arguments, fmt.Sprintf("cat %q", path)); err == nil || strings.Contains(out, "SENTINEL") || strings.Contains(out, "runtime_home") {
								t.Errorf("sandboxed cat read %s, written after launch: %s", path, out)
							}
						}
						out, err := codexSandboxRun(codex, test, arguments, fmt.Sprintf("cat %q", nextFile))
						readable := err == nil && strings.Contains(out, "SENTINEL")
						t.Logf("the custom home registered after launch: %s readable=%v", nextFile, readable)
						if readable && test.profile == "atlas_folder" {
							t.Errorf("a materialized folder read %s in its denied user home", nextFile)
						}
					})
				}
				// Positive control: the late files are readable outside the sandbox.
				for _, path := range append(paths, nextFile) {
					if _, err := os.ReadFile(path); err != nil {
						t.Fatalf("unsandboxed control %s: %v", path, err)
					}
				}
			})
		}
	}
}

// TestMigrationLeavesNoCredentialToAWorkerLaunchedBeforeItsHomeRegisteredUnderInstalledCodexSandbox
// launches every Codex worker profile of a Runtime home (an unregistered custom one, and the default
// one) before the Mac registers a late custom home H outside the user home, as one installed before
// does: machine.json without the credentials mark, the work source token and the Bus token start.sh
// leaves in H. Such a worker denies neither H nor its files: it reads both (the exposure). After
// MigrateCredentials with new credentials, the same worker reads no credential: H holds none, and the
// new ones are in the credential root, which it denied at launch although the root did not exist.
func TestMigrationLeavesNoCredentialToAWorkerLaunchedBeforeItsHomeRegisteredUnderInstalledCodexSandbox(t *testing.T) {
	codex, err := exec.LookPath("codex")
	if runtime.GOOS != "darwin" || err != nil {
		t.Skip("requires the installed Codex CLI on macOS")
	}
	requireNestedSeatbelt(t)
	for _, kind := range []string{"unregistered", "default"} {
		t.Run(kind+" home", func(t *testing.T) {
			user := installedCodexHome(t)
			outside, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			root, late := filepath.Join(user, credentialRoot), filepath.Join(outside, "runtime-h")
			home := map[string]string{"unregistered": filepath.Join(user, "runtime-b"), "default": filepath.Join(user, defaultRuntimeHome)}[kind]
			exposed := map[string]string{
				filepath.Join(late, "sources", "flow", "token"): "LATE-SOURCE-SENTINEL",
				filepath.Join(late, "server.token"):             "LATE-BUS-SENTINEL",
			}
			migrated := []string{filepath.Join(root, "sources", "flow", "token"), filepath.Join(root, "bus.token")}
			quietMac(t, nil, "")
			for _, test := range codexWorkerProfiles(t, user, home) {
				t.Run(test.name, func(t *testing.T) {
					// The launch state: no credential root and no late home.
					for _, path := range []string{filepath.Dir(root), late} {
						if err := os.RemoveAll(path); err != nil {
							t.Fatal(err)
						}
					}
					arguments, err := test.arguments()
					if err != nil {
						t.Fatal(err)
					}
					// The Mac installed before registers H later, its credentials in it.
					writeSentinels(t, exposed)
					writeSentinels(t, map[string]string{
						filepath.Join(root, "machine.json"): fmt.Sprintf(`{"machine":"mini","runtime_home":%q,"bus":{"registered":true}}`, late),
						filepath.Join(late, "server.json"):  `{"environment":"test","host":"core.example.ts.net","port":7594,"machine":"mini","token_file":"server.token","workers":["w1"],"tls":true}`,
					})
					if out, err := codexSandboxRun(codex, test, arguments, test.allowed); err != nil {
						t.Fatalf("sandboxed %q: %v %s", test.allowed, err, out)
					}
					for path := range exposed {
						if out, err := codexSandboxRun(codex, test, arguments, fmt.Sprintf("cat %q", path)); err != nil || !strings.Contains(out, "SENTINEL") {
							t.Fatalf("before the migration the worker cannot read %s, so this test shows nothing: %v %s", path, err, out)
						}
					}

					result, err := MigrateCredentials(Migration{User: user, Source: "flow", SourceToken: "ROOT-SOURCE-SENTINEL", BusToken: "ROOT-BUS-SENTINEL"})
					if err != nil || result["migrated"] != true {
						t.Fatalf("migration: %v %v", result, err)
					}
					for _, path := range append(slices.Sorted(maps.Keys(exposed)), migrated...) {
						if out, err := codexSandboxRun(codex, test, arguments, fmt.Sprintf("cat %q", path)); err == nil || strings.Contains(out, "SENTINEL") {
							t.Errorf("after the migration the worker read %s: %s", path, out)
						}
					}
					if out, _ := codexSandboxRun(codex, test, arguments, fmt.Sprintf("grep -r SENTINEL %q", late)); strings.Contains(out, "SENTINEL") {
						t.Errorf("after the migration the worker found a credential in the late home: %s", out)
					}
					// Positive control: the migrated credentials are in the root, readable outside the sandbox,
					// and none is left in the late home.
					for _, path := range migrated {
						if data, err := os.ReadFile(path); err != nil || !strings.Contains(string(data), "ROOT-") {
							t.Fatalf("unsandboxed control %s: %v", path, err)
						}
					}
					for path, data := range snapshotTree(t, late) {
						if strings.Contains(data, "SENTINEL") {
							t.Errorf("the migrated home still holds a credential: %s", path)
						}
					}
				})
			}
		})
	}
}

// TestProfilesDenyTheCredentialRootAbsentAtLaunch pins that every Codex and Claude worker profile
// names the credential root and the default Runtime home by path while neither exists (no ~/.config,
// no ~/.local, no machine.json), so that what an enrollment writes there later is denied. Codex and
// Claude render a non-glob path as a Seatbelt (subpath …) rule, which holds for a path created later.
func TestProfilesDenyTheCredentialRootAbsentAtLaunch(t *testing.T) {
	user := isolatedHomeIn(t, outsideSystemTemp(t))
	t.Setenv("TMPDIR", t.TempDir())
	home := filepath.Join(user, "runtime-b")
	profiles := codexWorkerProfiles(t, user, home)
	absent := otherRuntimePaths(user)
	for _, path := range []string{filepath.Join(user, ".config"), filepath.Join(user, ".local")} {
		if _, err := os.Lstat(path); !os.IsNotExist(err) {
			t.Fatalf("%s exists: %v", path, err)
		}
	}
	for _, test := range profiles {
		arguments, err := test.arguments()
		for _, path := range absent {
			if err != nil || strings.Count(arguments[3], quoted(path)+`="none"`) != 1 {
				t.Errorf("%s does not deny the absent %s: %v %q", test.name, path, err, arguments)
			}
		}
	}
	temporary := "/u/.ac-12345678"
	scope := materialize(t, home, filepath.Join(user, "work-"+filepath.Base(home)))
	inspector := filepath.Join(user, "bin", "atlas-runtime")
	for _, test := range []struct {
		name      string
		settings  func() (string, error)
		sandboxed bool
	}{
		{"Claude independent repository", func() (string, error) {
			return claudeRepositorySettings(testScope(filepath.Join(user, "repo")), temporary, home)
		}, true},
		{"Claude managed repository", func() (string, error) {
			return claudeRepositorySettings(testScope(filepath.Join(home, "workers", "w1", "repo")), temporary, home)
		}, true},
		{"Claude read-only", func() (string, error) { return claudeReadOnlySettings(filepath.Join(user, "project"), home) }, false},
		{"Claude folder", func() (string, error) { return claudeFolderSettings(scope, temporary, user, inspector) }, true},
	} {
		settings, err := test.settings()
		for _, path := range absent {
			// The file tools' Read rule, and in a Bash sandbox its denyRead and denyWrite.
			if err != nil || !strings.Contains(settings, `"Read(/`+path+`)"`) || test.sandboxed && strings.Count(settings, `"`+path+`"`) < 2 {
				t.Errorf("%s does not deny the absent %s: %v %s", test.name, path, err, settings)
			}
		}
	}
	for _, path := range []string{filepath.Join(user, ".config"), filepath.Join(user, ".local")} {
		if _, err := os.Lstat(path); !os.IsNotExist(err) {
			t.Fatalf("building a profile created %s: %v", path, err)
		}
	}
}
