package main

import (
	"bytes"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"unsafe"
)

// bootstrapMac is a scratch Mac for macos/bootstrap.sh: its user home, the Runtime home it installs
// into (outside the user home), and the released build installed already, whose CLI is a stub that
// records `credentials migrate` (its arguments and whether it got the new credentials) and answers
// `service status` from a file, and whose install.sh only records that it ran. No launch agent,
// keychain, download or Runtime process is touched.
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

// inTerminal runs command (bootstrap.sh, no token in its environment) on a terminal of its own, a
// pty that is its controlling terminal and its stdout and stderr (and stdin, unless command has
// one), as a person at the Mac does. Once a prompt has shown it types the next answer (echo is off
// before a prompt shows), and returns all the terminal showed.
func (mac *bootstrapMac) inTerminal(command *exec.Cmd, answers ...string) (string, error) {
	mac.t.Helper()
	master, err := os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		mac.t.Fatal(err)
	}
	defer master.Close()
	for _, request := range []uintptr{syscall.TIOCPTYGRANT, syscall.TIOCPTYUNLK} {
		if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, master.Fd(), request, 0); errno != 0 {
			mac.t.Fatal(errno)
		}
	}
	var name [128]byte
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, master.Fd(), syscall.TIOCPTYGNAME, uintptr(unsafe.Pointer(&name[0]))); errno != 0 {
		mac.t.Fatal(errno)
	}
	terminal, err := os.OpenFile(string(name[:bytes.IndexByte(name[:], 0)]), os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		mac.t.Fatal(err)
	}
	if command.Stdin == nil {
		command.Stdin = terminal
	}
	command.Stdout, command.Stderr = terminal, terminal
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true, Ctty: 1}
	err = command.Start()
	terminal.Close()
	if err != nil {
		mac.t.Fatal(err)
	}
	shown := make(chan []byte)
	go func() {
		defer close(shown)
		for {
			chunk := make([]byte, 4096)
			n, err := master.Read(chunk)
			if n > 0 {
				shown <- chunk[:n]
			}
			if err != nil {
				return
			}
		}
	}()
	var seen []byte
	for i, answer := range answers {
		for bytes.Count(seen, tokenPrompt) <= i {
			chunk, open := <-shown
			if !open {
				err := command.Wait()
				mac.t.Fatalf("no prompt %d (%v): %s", i+1, err, seen)
			}
			seen = append(seen, chunk...)
		}
		if _, err := master.Write([]byte(answer + "\n")); err != nil {
			mac.t.Fatal(err)
		}
	}
	for chunk := range shown {
		seen = append(seen, chunk...)
	}
	return string(seen), command.Wait()
}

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
		if got := mac.read(filepath.Join(mac.logs, "migrate")); got != "credentials migrate --runtime-home "+mac.home+" --source flow source-token=given bus-token=given\n" {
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

// TestBootstrapAsksForTheTokensOnTheTerminal: with --ask-tokens (the command Control prints, which
// holds no token), each token not in the environment is asked for on the terminal and read with
// echo off, so it is no shell input and no history holds it, and it is never shown; also when the
// script itself comes on stdin (curl … | zsh). An empty answer keeps the stored one. Without a
// terminal it refuses, a dry run asks nothing, and the environment (automation) is taken without
// asking.
func TestBootstrapAsksForTheTokensOnTheTerminal(t *testing.T) {
	source, bus := filepath.Join("sources", "flow", "token"), "bus.token"
	script, err := os.ReadFile("macos/bootstrap.sh")
	if err != nil {
		t.Fatal(err)
	}
	for _, way := range []string{"a new Mac", "a new Mac with the script on stdin"} {
		t.Run(way, func(t *testing.T) {
			mac := newBootstrapMac(t)
			command := mac.command([]string{"--ask-tokens"})
			if strings.HasSuffix(way, "stdin") {
				command.Args = append([]string{"/bin/zsh", "-s", "--"}, command.Args[2:]...)
				command.Stdin = bytes.NewReader(script)
			}
			out, err := mac.inTerminal(command, "NEW-SOURCE", "NEW-BUS")
			if err != nil {
				t.Fatalf("bootstrap: %v %s", err, out)
			}
			if !strings.Contains(out, "paste the work source token") || !strings.Contains(out, "paste the Bus token") {
				t.Errorf("not asked: %s", out)
			}
			if strings.Contains(out, "NEW-") {
				t.Errorf("the terminal shows a token: %s", out)
			}
			if mac.read(filepath.Join(mac.root, source)) != "NEW-SOURCE" || mac.read(filepath.Join(mac.root, bus)) != "NEW-BUS" ||
				!mac.marked() || mac.read(filepath.Join(mac.logs, "install")) != "ran\n" {
				t.Errorf("a new Mac's credentials: %s", out)
			}
			// Again, with empty answers: the stored ones stay, nothing is written.
			out, err = mac.inTerminal(mac.command([]string{"--ask-tokens"}), "", "")
			if err != nil || strings.Contains(out, "install: write") {
				t.Fatalf("bootstrap again: %v %s", err, out)
			}
			if mac.read(filepath.Join(mac.root, source)) != "NEW-SOURCE" || mac.read(filepath.Join(mac.root, bus)) != "NEW-BUS" {
				t.Errorf("an empty answer replaced a stored token")
			}
		})
	}

	t.Run("a Mac installed before: the migration gets them", func(t *testing.T) {
		mac := newBootstrapMac(t)
		mac.legacy()
		out, err := mac.inTerminal(mac.command([]string{"--ask-tokens"}), "NEW-SOURCE", "NEW-BUS")
		if err != nil {
			t.Fatalf("bootstrap: %v %s", err, out)
		}
		if got := mac.read(filepath.Join(mac.logs, "migrate")); got != "credentials migrate --runtime-home "+mac.home+" --source flow source-token=given bus-token=given\n" {
			t.Errorf("credentials migrate ran as %q", got)
		}
		if strings.Contains(out, "NEW-") || !mac.marked() {
			t.Errorf("after the migration: marked %v, out %s", mac.marked(), out)
		}
	})

	t.Run("no answer where none is stored", func(t *testing.T) {
		mac := newBootstrapMac(t)
		out, err := mac.inTerminal(mac.command([]string{"--ask-tokens"}), "", "")
		if err == nil || !strings.Contains(out, "the work source token is needed") {
			t.Fatalf("bootstrap: %v %s", err, out)
		}
		if mac.read(filepath.Join(mac.root, bus)) != "" || mac.read(filepath.Join(mac.logs, "install")) != "" {
			t.Errorf("it went on: %s", out)
		}
	})

	t.Run("a token that is none", func(t *testing.T) {
		mac := newBootstrapMac(t)
		out, err := mac.inTerminal(mac.command([]string{"--ask-tokens"}), "NEW SOURCE'; touch x", "NEW-BUS")
		if err == nil || !strings.Contains(out, "ATLAS_WORK_SOURCE_TOKEN holds characters a token does not") || strings.Contains(out, "NEW") {
			t.Fatalf("bootstrap: %v %s", err, out)
		}
		if mac.read(filepath.Join(mac.root, source)) != "" {
			t.Errorf("it stored it")
		}
	})

	t.Run("without a terminal", func(t *testing.T) {
		mac := newBootstrapMac(t)
		out, err := mac.command([]string{"--ask-tokens"}).CombinedOutput()
		if err == nil || !strings.Contains(string(out), "there is none to ask for the work source token on") {
			t.Fatalf("bootstrap: %v %s", err, out)
		}
		if mac.read(filepath.Join(mac.logs, "install")) != "" {
			t.Errorf("it went on: %s", out)
		}
	})

	t.Run("a dry run asks nothing", func(t *testing.T) {
		mac := newBootstrapMac(t)
		out, err := mac.command([]string{"--ask-tokens", "--dry-run"}).CombinedOutput()
		if err != nil || !strings.Contains(string(out), "would ask for the work source token") ||
			!strings.Contains(string(out), "would ask for the Bus token") || !strings.Contains(string(out), "would write "+filepath.Join(mac.root, source)) {
			t.Fatalf("bootstrap: %v %s", err, out)
		}
		if mac.read(filepath.Join(mac.root, source)) != "" || mac.read(filepath.Join(mac.root, bus)) != "" || mac.read(filepath.Join(mac.logs, "install")) != "" {
			t.Errorf("a dry run changed something: %s", out)
		}
	})

	t.Run("tokens in the environment (automation) are not asked for", func(t *testing.T) {
		mac := newBootstrapMac(t)
		out, err := mac.command([]string{"--ask-tokens"}, "ATLAS_WORK_SOURCE_TOKEN=NEW-SOURCE", "ATLAS_BUS_TOKEN=NEW-BUS").CombinedOutput()
		if err != nil || strings.Contains(string(out), "paste") {
			t.Fatalf("bootstrap: %v %s", err, out)
		}
		if mac.read(filepath.Join(mac.root, source)) != "NEW-SOURCE" || mac.read(filepath.Join(mac.root, bus)) != "NEW-BUS" {
			t.Errorf("the environment's tokens: %s", out)
		}
	})
}
