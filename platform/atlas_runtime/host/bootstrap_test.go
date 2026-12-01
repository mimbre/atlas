package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"
)

// bootstrapMac is a scratch Mac for macos/bootstrap.sh: its user home, the Runtime home it installs
// into (outside the user home), and the released build installed already, whose CLI is a stub that
// records `credentials migrate` (its arguments and whether it got the new credentials) and
// `credentials check-identity` (answering no change, or running the real CLI once realCLI built
// it), and answers `service status` from a file, and whose install.sh only records that it ran. No
// launch agent, keychain, download or Runtime process is touched.
type bootstrapMac struct {
	t                      *testing.T
	user, home, root, logs string
}

func newBootstrapMac(t *testing.T) *bootstrapMac {
	t.Helper()
	if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
		t.Skip("bootstrap.sh installs on Apple silicon Macs only")
	}
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	mac := &bootstrapMac{t: t, user: filepath.Join(base, "user"), home: filepath.Join(base, "elsewhere", "rt"), logs: filepath.Join(base, "logs")}
	mac.root = filepath.Join(mac.user, ".config", "atlas-runtime")
	release := filepath.Join(mac.user, ".local", "share", "atlas-runtime", "releases", "b1")
	stub := `#!/bin/zsh
case "$1 $2" in
  "service status") cat ` + mac.logs + `/status 2>/dev/null || print -r -- '{"service":"stopped"}' ;;
  "credentials migrate")
    print -r -- "$* source-token=${ATLAS_WORK_SOURCE_TOKEN:+given} bus-token=${ATLAS_BUS_TOKEN:+given}" >> ` + mac.logs + `/migrate
    [[ -f ` + mac.logs + `/refuse ]] && { print -u2 -r -- '{"error":"a Runtime runs on this Mac"}'; exit 1 }
    print -r -- '{"credentials":"root","migrated":true,"removed":["/h/sources/flow/token"],"revoke":["revoke the old one"]}' ;;
  "credentials check-identity")
    print -r -- "$*" >> ` + mac.logs + `/check
    [[ -f ` + mac.logs + `/real-cli ]] && exec $(<` + mac.logs + `/real-cli) "$@"
    print -r -- '{"changes":false}' ;;
  *) exit 2 ;;
esac
`
	files := map[string]string{
		filepath.Join(release, "bin", "atlas-runtime"):                              stub,
		filepath.Join(release, "BUILD"):                                             "b1",
		filepath.Join(release, "platform/atlas_runtime/host/macos/install.sh"):      "print -r -- ran >> " + mac.logs + "/install\n",
		filepath.Join(base, "tools", "elixir"):                                      "#!/bin/sh\n",
		filepath.Join(base, "tools", "erl"):                                         "#!/bin/sh\n",
		filepath.Join(mac.logs, ".keep"):                                            "",
		filepath.Join(mac.user, ".local", "bin", ".keep"):                           "",
		filepath.Join(mac.home, ".keep"):                                            "",
		filepath.Join(mac.root, ".keep"):                                            "",
		filepath.Join(mac.user, ".local", "share", "atlas-runtime", "rel", ".keep"): "",
	}
	for path, body := range files {
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(filepath.Join(release, "bin", "atlas-runtime"), filepath.Join(mac.user, ".local", "bin", "atlas-runtime")); err != nil {
		t.Fatal(err)
	}
	return mac
}

// legacy lays out a Mac installed before: machine.json without the mark, the source token and a
// Bus token left in the Runtime home.
func (mac *bootstrapMac) legacy() {
	mac.write(filepath.Join(mac.root, "machine.json"), fmt.Sprintf(`{"machine":"mini","environment":"test","runtime_home":%q,"workers":["w1"],"path":"/usr/bin","bus":{"host":"127.0.0.1","port":7595}}`, mac.home))
	mac.write(filepath.Join(mac.home, "sources", "flow", "token"), "OLD-SOURCE")
	mac.write(filepath.Join(mac.home, "server.token"), "OLD-BUS")
}

func (mac *bootstrapMac) write(path, body string) {
	mac.t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		mac.t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body), 0600); err != nil {
		mac.t.Fatal(err)
	}
}

func (mac *bootstrapMac) read(path string) string {
	data, _ := os.ReadFile(path)
	return string(data)
}

// command is bootstrap.sh for machine mini with a registered Bus token over TLS, args and env added,
// in a session of its own without a terminal: /dev/tty does not open there.
func (mac *bootstrapMac) command(args []string, env ...string) *exec.Cmd {
	command := exec.Command("/bin/zsh", append([]string{"macos/bootstrap.sh", "--build", "b1", "--environment", "test", "--machine", "mini",
		"--workers", "w1", "--source-url", "https://flow.example.ts.net", "--runtime-home", mac.home,
		"--path", filepath.Join(filepath.Dir(mac.logs), "tools") + ":/usr/bin:/bin", "--bus-host", "core.example.ts.net",
		"--bus-port", "7594", "--no-code", "--releases", filepath.Join(mac.user, ".local", "share", "atlas-runtime", "rel")}, args...)...)
	command.Env = append([]string{"HOME=" + mac.user, "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR=" + filepath.Dir(mac.logs)}, env...)
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	return command
}

// run runs bootstrap.sh without a terminal, env added.
func (mac *bootstrapMac) run(env ...string) (string, error) {
	out, err := mac.command(nil, env...).CombinedOutput()
	return string(out), err
}

// tokenPrompt ends each question --ask-tokens asks on the terminal.
var tokenPrompt = []byte("(not shown; empty keeps the one stored): ")

func (mac *bootstrapMac) marked() bool {
	return strings.Contains(mac.read(filepath.Join(mac.root, "machine.json")), `"credentials": "root"`)
}

// TestBootstrapMigratesAMacInstalledBeforeOnlyThroughTheMigration: on a Mac installed before, the
// install command writes no credential into the root itself; it needs new credentials, refuses while
// a Runtime runs, and hands them to `credentials migrate` after installing its build. Only when the
// migration succeeds does it mark machine.json and load the launch agents, and it shows what to
// revoke. A refused migration leaves the Mac unmarked, with nothing installed.
func TestBootstrapMigratesAMacInstalledBeforeOnlyThroughTheMigration(t *testing.T) {
	sourceToken, busToken := "ATLAS_WORK_SOURCE_TOKEN=NEW-SOURCE", "ATLAS_BUS_TOKEN=NEW-BUS"

	t.Run("without a new source credential", func(t *testing.T) {
		mac := newBootstrapMac(t)
		mac.legacy()
		out, err := mac.run(busToken)
		if err == nil || !strings.Contains(out, "a new work source token is needed") {
			t.Fatalf("bootstrap: %v %s", err, out)
		}
		if mac.read(filepath.Join(mac.logs, "migrate")) != "" || mac.marked() || mac.read(filepath.Join(mac.logs, "install")) != "" {
			t.Errorf("it went on")
		}
	})

	t.Run("while a Runtime runs", func(t *testing.T) {
		mac := newBootstrapMac(t)
		mac.legacy()
		mac.write(filepath.Join(mac.logs, "status"), `{"mode":"running","incarnation":"i1"}`)
		out, err := mac.run(sourceToken, busToken)
		if err == nil || !strings.Contains(out, "launchctl bootout") || !strings.Contains(out, "service stop") {
			t.Fatalf("bootstrap: %v %s", err, out)
		}
		if mac.read(filepath.Join(mac.logs, "migrate")) != "" || mac.marked() {
			t.Errorf("it went on")
		}
	})

	t.Run("the migration refuses", func(t *testing.T) {
		mac := newBootstrapMac(t)
		mac.legacy()
		mac.write(filepath.Join(mac.logs, "refuse"), "")
		out, err := mac.run(sourceToken, busToken)
		if err == nil || !strings.Contains(out, "a Runtime runs on this Mac") || !strings.Contains(out, "were not migrated") {
			t.Fatalf("bootstrap: %v %s", err, out)
		}
		if mac.marked() || mac.read(filepath.Join(mac.logs, "install")) != "" {
			t.Errorf("a refused migration left the Mac marked or installed")
		}
	})

	t.Run("the migration runs", func(t *testing.T) {
		mac := newBootstrapMac(t)
		mac.legacy()
		out, err := mac.run(sourceToken, busToken)
		if err != nil {
			t.Fatalf("bootstrap: %v %s", err, out)
		}
		if got := mac.read(filepath.Join(mac.logs, "migrate")); got != "credentials migrate --runtime-home "+mac.home+" --source flow --machine mini --registered=true source-token=given bus-token=given\n" {
			t.Errorf("credentials migrate ran as %q", got)
		}
		for _, path := range []string{filepath.Join(mac.root, "sources", "flow", "token"), filepath.Join(mac.root, "bus.token")} {
			if _, err := os.Lstat(path); !os.IsNotExist(err) {
				t.Errorf("bootstrap itself wrote %s on a Mac installed before: %v", path, err)
			}
		}
		if !mac.marked() || mac.read(filepath.Join(mac.logs, "install")) != "ran\n" ||
			!strings.Contains(out, "to do: revoke the old one") || !strings.Contains(out, "removed /h/sources/flow/token") {
			t.Errorf("after the migration: marked %v, out %s", mac.marked(), out)
		}
		if strings.Contains(out, "NEW-") {
			t.Errorf("the output shows a token: %s", out)
		}
	})

	t.Run("a new Mac", func(t *testing.T) {
		mac := newBootstrapMac(t)
		out, err := mac.run(sourceToken, busToken)
		if err != nil {
			t.Fatalf("bootstrap: %v %s", err, out)
		}
		if mac.read(filepath.Join(mac.logs, "migrate")) != "" {
			t.Errorf("a new Mac was migrated")
		}
		if mac.read(filepath.Join(mac.root, "sources", "flow", "token")) != "NEW-SOURCE" || mac.read(filepath.Join(mac.root, "bus.token")) != "NEW-BUS" || !mac.marked() {
			t.Errorf("a new Mac's credentials: %s", out)
		}
	})
}

// realCLI builds this CLI and has the stub run it for `credentials check-identity`.
func (mac *bootstrapMac) realCLI() {
	mac.t.Helper()
	path := filepath.Join(mac.t.TempDir(), "atlas-runtime")
	if out, err := exec.Command("go", "build", "-o", path, ".").CombinedOutput(); err != nil {
		mac.t.Fatalf("go build: %v %s", err, out)
	}
	mac.write(filepath.Join(mac.logs, "real-cli"), path)
}

// markedRegistered lays out a Mac installed from Control as mini: machine.json marked, its Bus
// token registered, both credentials in the root, server.json naming mini, and a lease granted
// without a capability still running in the Work store (as AtlasRuntime.Work.Store writes it).
func (mac *bootstrapMac) markedRegistered() {
	mac.write(filepath.Join(mac.root, "machine.json"), fmt.Sprintf(`{"machine":"mini","environment":"test","runtime_home":%q,"credentials":"root","workers":["w1"],"path":"/usr/bin","bus":{"host":"core.example.ts.net","port":7594,"tls":true,"registered":true}}`, mac.home))
	mac.write(filepath.Join(mac.root, "sources", "flow", "token"), "SOURCE")
	mac.write(filepath.Join(mac.root, "bus.token"), "BUS")
	mac.write(filepath.Join(mac.home, "server.json"), `{"environment":"test","host":"core.example.ts.net","port":7594,"machine":"mini","workers":["w1"]}`)
	mac.write(filepath.Join(mac.home, "work", "w-legacy.json"), `{"attempts":[{"attempt":1,"quiescent":false,"state":"running","timestamps":{"received_at":"2026-11-30T10:00:00Z","running_at":"2026-11-30T10:00:00Z"}}],"client":"source:flow","client_key":"lease-legacy","format_version":1,"idempotency_key":"lease-legacy","request":{"cost_class":"standard","instructions":"Do the thing.","profile":"deep_coding","title":"Fix it","workspace":{"branch":"b","kind":"repository","url":"https://example.test/r.git"}},"revision":3,"sequence":7,"work_id":"w-legacy"}`)
}

// TestBootstrapChecksTheRuntimeIdOnAMarkedMac: on a Mac installed from Control already, an install
// as another machine changes the runtime id the Runtime polls as; while the Runtime may still hold a
// lease it refuses before it writes anything (the installed CLI's check-identity), a dry run reports
// it, and an install as the same machine goes on.
func TestBootstrapChecksTheRuntimeIdOnAMarkedMac(t *testing.T) {
	t.Run("as another machine", func(t *testing.T) {
		mac := newBootstrapMac(t)
		mac.markedRegistered()
		mac.realCLI()
		machine := mac.read(filepath.Join(mac.root, "machine.json"))
		out, err := mac.command([]string{"--machine", "new-mac"}).CombinedOutput()
		if err == nil || !strings.Contains(string(out), filepath.Join(mac.home, "work", "w-legacy.json")) ||
			!strings.Contains(string(out), `polls as \"mini\", after the migration as \"new-mac\"`) {
			t.Fatalf("not refused naming the holding: %v %s", err, out)
		}
		if mac.read(filepath.Join(mac.root, "machine.json")) != machine || mac.read(filepath.Join(mac.logs, "install")) != "" ||
			mac.read(filepath.Join(mac.root, "bus.token")) != "BUS" {
			t.Errorf("a refusal changed something: %s", out)
		}
		out, err = mac.command([]string{"--machine", "new-mac", "--dry-run"}).CombinedOutput()
		if err != nil || !strings.Contains(string(out), "would refuse: this install would change the runtime id") {
			t.Errorf("a dry run does not report it: %v %s", err, out)
		}
	})

	t.Run("as the same machine", func(t *testing.T) {
		mac := newBootstrapMac(t)
		mac.markedRegistered()
		mac.realCLI()
		out, err := mac.run()
		if err != nil || mac.read(filepath.Join(mac.logs, "install")) != "ran\n" {
			t.Fatalf("bootstrap: %v %s", err, out)
		}
		if got := mac.read(filepath.Join(mac.logs, "check")); got != "credentials check-identity --runtime-home "+mac.home+" --machine mini --registered=true\n" {
			t.Errorf("check-identity ran as %q", got)
		}
	})

	// Its Bus token lost, installed with the core secret's (Infisical) instead: machine.json will not
	// say registered, so the Runtime polls as the host name, not mini, whatever machine.json says now.
	t.Run("as the same machine no longer registered", func(t *testing.T) {
		mac := newBootstrapMac(t)
		mac.markedRegistered()
		if err := os.Remove(filepath.Join(mac.root, "bus.token")); err != nil {
			t.Fatal(err)
		}
		mac.realCLI()
		tools := filepath.Join(filepath.Dir(mac.logs), "tools")
		// The keychain and the Infisical CLI, stubbed: the Mac's own are not touched.
		for _, name := range []string{"security", "infisical"} {
			mac.write(filepath.Join(tools, name), "#!/bin/sh\nexit 0\n")
			if err := os.Chmod(filepath.Join(tools, name), 0700); err != nil {
				t.Fatal(err)
			}
		}
		machine := mac.read(filepath.Join(mac.root, "machine.json"))
		out, err := mac.command([]string{"--infisical-project-id", "p1", "--infisical-domain", "https://infisical.example.test"},
			"PATH="+tools+":/usr/bin:/bin:/usr/sbin:/sbin").CombinedOutput()
		if err == nil || !strings.Contains(string(out), filepath.Join(mac.home, "work", "w-legacy.json")) ||
			!strings.Contains(string(out), `polls as \"mini\", after the migration as \"`) {
			t.Fatalf("not refused naming the holding: %v %s", err, out)
		}
		if got := mac.read(filepath.Join(mac.logs, "check")); got != "credentials check-identity --runtime-home "+mac.home+" --machine mini --registered=false\n" {
			t.Errorf("check-identity ran as %q", got)
		}
		if mac.read(filepath.Join(mac.root, "machine.json")) != machine || mac.read(filepath.Join(mac.logs, "install")) != "" {
			t.Errorf("a refusal changed something: %s", out)
		}
	})
}
