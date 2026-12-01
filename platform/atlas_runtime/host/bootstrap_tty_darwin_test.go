//go:build darwin

package main

// The token prompts on a real terminal: a pseudo-terminal opened with macOS's ioctls (the
// installer itself is macOS's).

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"unsafe"
)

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
		if got := mac.read(filepath.Join(mac.logs, "migrate")); got != "credentials migrate --runtime-home "+mac.home+" --source flow --machine mini --registered=true source-token=given bus-token=given\n" {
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
