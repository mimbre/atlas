package main

import (
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

// macos/start.sh stays with the service it started: once backend.sock is gone it exits 0 when
// service.lock says the Runtime was stopped (launchd leaves it), and non-zero when the VM died
// (launchd, KeepAlive on a failed exit, starts it again).
func TestStartScriptExitsByHowTheRuntimeWent(t *testing.T) {
	for _, test := range []struct {
		name    string
		stopped bool
		exit    int
	}{{"service stop", true, 0}, {"the VM died", false, 1}} {
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()
			user := t.TempDir()
			home := socketDirectory(t)
			tools := filepath.Join(user, "tools")
			config := filepath.Join(user, ".config", "atlas-runtime")
			for _, dir := range []string{tools, config} {
				if err := os.MkdirAll(dir, 0700); err != nil {
					t.Fatal(err)
				}
			}
			bus, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			defer bus.Close()
			machine := fmt.Sprintf(`{"machine":"mini","environment":"test","runtime_home":%q,"workers":["w1"],"path":%q,`+
				`"bus":{"host":"127.0.0.1","port":%d,"tls":true,"registered":true}}`,
				home, tools+":/usr/bin:/bin", bus.Addr().(*net.TCPAddr).Port)
			for path, body := range map[string]string{
				filepath.Join(config, "machine.json"): machine,
				filepath.Join(config, "bus.token"):    "BUS",
				filepath.Join(tools, "atlas-runtime"): "#!/bin/sh\n[ \"$*\" = 'service start' ] || exit 9\n",
				filepath.Join(home, "service.lock"):   "",
			} {
				if err := os.WriteFile(path, []byte(body), 0700); err != nil {
					t.Fatal(err)
				}
			}
			backend, err := net.Listen("unix", filepath.Join(home, backendSocket))
			if err != nil {
				t.Fatal(err)
			}
			defer backend.Close()
			// A killed VM leaves its socket file behind, nobody listening.
			backend.(*net.UnixListener).SetUnlinkOnClose(test.stopped)

			script := exec.Command("/bin/zsh", "macos/start.sh")
			script.Env = []string{"HOME=" + user}
			ended := make(chan error, 1)
			if err := script.Start(); err != nil {
				t.Fatal(err)
			}
			go func() { ended <- script.Wait() }()
			select {
			case err := <-ended:
				t.Fatalf("start.sh ended while the Runtime runs: %v", err)
			case <-time.After(2 * time.Second):
			}
			if test.stopped {
				os.WriteFile(filepath.Join(home, "service.lock"), []byte("stopped\n"), 0600)
			}
			backend.Close()
			select {
			case err = <-ended:
			case <-time.After(15 * time.Second):
				script.Process.Kill()
				t.Fatal("start.sh still runs after backend.sock went")
			}
			code := 0
			var exit *exec.ExitError
			if errors.As(err, &exit) {
				code = exit.ExitCode()
			} else if err != nil {
				t.Fatal(err)
			}
			if code != test.exit {
				t.Fatalf("start.sh exited %d, want %d", code, test.exit)
			}
		})
	}
}
