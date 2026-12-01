package host

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"
)

// legacyMac is a Mac installed before the credential root (IS-Atlas-116): machine.json registers a
// custom Runtime home outside the user home, without the credentials mark, and the home holds the work
// source's token and the Bus token start.sh left there (server.json names it). It answers the user
// home, the credential root and the Runtime home.
func legacyMac(t *testing.T, machineFields string) (user, root, home string) {
	t.Helper()
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	user, home = filepath.Join(base, "user"), filepath.Join(base, "elsewhere", "rt")
	root = filepath.Join(user, credentialRoot)
	writeSentinels(t, map[string]string{
		filepath.Join(root, "machine.json"):                   fmt.Sprintf(`{"machine": "mini", "runtime_home": %q, "workers": ["w1"]%s}`, home, machineFields),
		filepath.Join(home, "sources", "flow", "token"):       "OLD-SOURCE-TOKEN\n",
		filepath.Join(home, "sources", "flow", "store.json"):  "{}",
		filepath.Join(home, "sources", "local", "queue.json"): "{}",
		filepath.Join(home, "server.token"):                   "OLD-BUS-TOKEN",
		filepath.Join(home, "server.json"):                    `{"environment":"test","host":"127.0.0.1","port":7595,"machine":"mini","token_file":"server.token","workers":["w1"]}`,
	})
	return user, root, home
}

// quietMac stubs the migration's view of the Mac: no process, no launch agent loaded, the core
// secret's Bus token secret.sh would read, and the host name the machine's (server.json's "mini"),
// so the runtime id the Runtime polls as stays the same.
func quietMac(t *testing.T, table []listedProcess, coreBus string) {
	t.Helper()
	processes, agent, secret, host := migrationProcesses, launchAgentLoaded, coreSecretBusToken, hostName
	t.Cleanup(func() {
		migrationProcesses, launchAgentLoaded, coreSecretBusToken, hostName = processes, agent, secret, host
	})
	migrationProcesses = func() ([]listedProcess, error) { return table, nil }
	launchAgentLoaded = func() (bool, error) { return false, nil }
	hostName = func() (string, error) { return "mini.local", nil }
	coreSecretBusToken = func(string) (string, error) {
		if coreBus == "" {
			return "", errors.New("exit status 1")
		}
		return coreBus, nil
	}
}

// snapshotTree is every file below dirs with its content, to show a refusal changed nothing.
func snapshotTree(t *testing.T, dirs ...string) map[string]string {
	t.Helper()
	files := map[string]string{}
	for _, dir := range dirs {
		filepath.Walk(dir, func(path string, info os.FileInfo, err error) error {
			if err == nil && info.Mode().IsRegular() && !strings.HasSuffix(path, ".lock") {
				data, _ := os.ReadFile(path)
				files[path] = string(data)
			}
			return nil
		})
	}
	return files
}

func readJSON(t *testing.T, path string) map[string]any {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var value map[string]any
	if err = json.Unmarshal(data, &value); err != nil {
		t.Fatal(err)
	}
	return value
}

// TestMigrationMovesEveryCredentialIntoTheRootAndMarks: with the core secret's Bus token (Infisical)
// and a new work source credential, every credential file leaves the Runtime home (the source's
// token, server.token, server.token.tmp), the new source token is written into the root (0600),
// server.json points at the root's bus.token, machine.json is marked with its other fields kept, and
// the source's other files stay. The answer names the revocations left to the operator.
func TestMigrationMovesEveryCredentialIntoTheRootAndMarks(t *testing.T) {
	user, root, home := legacyMac(t, `, "infisical": {"env": "test"}, "bus": {"host": "127.0.0.1", "port": 7595}`)
	writeSentinels(t, map[string]string{
		filepath.Join(home, "server.token.tmp"):                        "OLD-BUS-TOKEN-TMP",
		filepath.Join(home, "sources", "flow", "leases", "lease-1"):    "LEASE-CAPABILITY",
		filepath.Join(home, "sources", "flow", "leases", ".partial-7"): "LEASE-PART",
	})
	quietMac(t, nil, "NEW-CORE-BUS-TOKEN")

	result, err := MigrateCredentials(Migration{User: user, Source: "flow", SourceToken: "NEW-SOURCE-TOKEN"})
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"sources/flow/token", "server.token", "server.token.tmp", "sources/flow/leases"} {
		if _, err := os.Lstat(filepath.Join(home, name)); !os.IsNotExist(err) {
			t.Errorf("%s is still in the Runtime home: %v", name, err)
		}
	}
	for _, name := range []string{"sources/flow/store.json", "sources/local/queue.json"} {
		if _, err := os.Stat(filepath.Join(home, name)); err != nil {
			t.Errorf("the migration removed %s, no credential: %v", name, err)
		}
	}
	token := filepath.Join(root, "sources", "flow", "token")
	if data, err := os.ReadFile(token); err != nil || string(data) != "NEW-SOURCE-TOKEN" {
		t.Errorf("the root's source token: %q %v", data, err)
	}
	if info, err := os.Stat(token); err != nil || info.Mode().Perm() != 0600 {
		t.Errorf("the root's source token mode: %v %v", info, err)
	}
	if _, err := os.Lstat(filepath.Join(root, "bus.token")); !os.IsNotExist(err) {
		t.Errorf("the core secret's Bus token was written into the root (start.sh writes it only while it starts): %v", err)
	}
	server := readJSON(t, filepath.Join(home, "server.json"))
	if server["token_file"] != filepath.Join(root, "bus.token") || server["machine"] != "mini" {
		t.Errorf("server.json: %v", server)
	}
	machine := readJSON(t, filepath.Join(root, "machine.json"))
	if machine["credentials"] != "root" || machine["machine"] != "mini" || machine["runtime_home"] != home || machine["infisical"] == nil {
		t.Errorf("machine.json: %v", machine)
	}
	capability := filepath.Join(root, "sources", "flow", "leases", "lease-1")
	if data, err := os.ReadFile(capability); err != nil || string(data) != "LEASE-CAPABILITY" {
		t.Errorf("the lease capability was not moved into the root: %q %v", data, err)
	}
	for path, mode := range map[string]os.FileMode{capability: 0600, filepath.Dir(capability): 0700 | os.ModeDir, filepath.Dir(filepath.Dir(capability)): 0700 | os.ModeDir} {
		if info, err := os.Lstat(path); err != nil || info.Mode() != mode {
			t.Errorf("%s: %v %v, want %v", path, info.Mode(), err, mode)
		}
	}
	if entries, _ := os.ReadDir(filepath.Dir(capability)); len(entries) != 1 {
		t.Errorf("the root's lease folder holds more than the capability (a partial write moved?): %v", entries)
	}
	removed, _ := result["removed"].([]string)
	if result["migrated"] != true || len(removed) != 4 || !slices.Contains(result["written"].([]string), token) || !slices.Equal(result["moved"].([]string), []string{capability}) {
		t.Errorf("result: %v", result)
	}
	revoke := strings.Join(result["revoke"].([]string), "\n")
	for _, want := range []string{"--new-credential --revoke-old", "ATLAS_WORK_SOURCE_CREDENTIALS", "ATLAS_BUS_LINK_TOKEN", "mini"} {
		if !strings.Contains(revoke, want) {
			t.Errorf("the revocations name no %q: %s", want, revoke)
		}
	}

	// A second run on the migrated Mac changes nothing and checks nothing: a Runtime may run again.
	quietMac(t, []listedProcess{{pid: 10, ppid: 1, pgid: 10, uid: os.Getuid(), command: "beam.smp -- -extra platform/atlas_runtime/host/service.exs " + home}}, "")
	launchAgentLoaded = func() (bool, error) { return true, nil }
	before := snapshotTree(t, root, home)
	if again, err := MigrateCredentials(Migration{User: user}); err != nil || again["migrated"] != false {
		t.Errorf("a second run: %v %v", again, err)
	}
	if after := snapshotTree(t, root, home); !mapsEqual(before, after) {
		t.Errorf("a second run changed files")
	}
}

// TestMigrationRefusesALeaseCapabilityItCannotMove: a capability in the root with another value for
// the same lease, a home capability that is no regular file, or a symbolic link where the root's
// lease folder goes, is refused before anything changes. An equal one in the root (a run before
// moved it) is no conflict.
func TestMigrationRefusesALeaseCapabilityItCannotMove(t *testing.T) {
	for _, test := range []struct {
		name  string
		setup func(t *testing.T, root, home string)
		why   string
	}{
		{"another value in the root", func(t *testing.T, root, _ string) {
			writeSentinels(t, map[string]string{filepath.Join(root, "sources", "flow", "leases", "lease-1"): "OTHER"})
		}, "conflicts with"},
		{"a symbolic link in the home", func(t *testing.T, root, home string) {
			if err := os.Symlink(filepath.Join(root, "machine.json"), filepath.Join(home, "sources", "flow", "leases", "lease-2")); err != nil {
				t.Fatal(err)
			}
		}, "is no lease capability file"},
		{"a symbolic link for the root's lease folder", func(t *testing.T, root, _ string) {
			if err := os.MkdirAll(filepath.Join(root, "sources", "flow"), 0700); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(t.TempDir(), filepath.Join(root, "sources", "flow", "leases")); err != nil {
				t.Fatal(err)
			}
		}, "is no folder"},
	} {
		t.Run(test.name, func(t *testing.T) {
			user, root, home := legacyMac(t, `, "infisical": {}`)
			writeSentinels(t, map[string]string{filepath.Join(home, "sources", "flow", "leases", "lease-1"): "LEASE-CAPABILITY"})
			test.setup(t, root, home)
			quietMac(t, nil, "NEW-CORE-BUS")
			before := snapshotTree(t, root, home)
			_, err := MigrateCredentials(Migration{User: user, Source: "flow", SourceToken: "NEW-SOURCE"})
			if err == nil || !strings.Contains(err.Error(), test.why) {
				t.Fatalf("not refused for %q: %v", test.why, err)
			}
			if after := snapshotTree(t, root, home); !mapsEqual(before, after) {
				t.Errorf("a refusal changed files")
			}
		})
	}

	t.Run("an equal one in the root", func(t *testing.T) {
		user, root, home := legacyMac(t, `, "infisical": {}`)
		writeSentinels(t, map[string]string{
			filepath.Join(home, "sources", "flow", "leases", "lease-1"): "LEASE-CAPABILITY",
			filepath.Join(root, "sources", "flow", "leases", "lease-1"): "LEASE-CAPABILITY",
		})
		quietMac(t, nil, "NEW-CORE-BUS")
		if _, err := MigrateCredentials(Migration{User: user, Source: "flow", SourceToken: "NEW-SOURCE"}); err != nil {
			t.Fatal(err)
		}
		if _, err := os.Lstat(filepath.Join(home, "sources", "flow", "leases")); !os.IsNotExist(err) {
			t.Errorf("the home's lease folder is left: %v", err)
		}
	})
}

// TestMigrationRefusesAHeldLeaseWhenTheRuntimeIdChanges: unmarked, the Runtime polls as its host
// name; marked with credentials registered through Control, as server.json's machine. When they
// differ, Flow fences every lease granted before, so the migration refuses while the puller holds
// one (its capability in the home), changing nothing, and goes on once the Runtime reported them
// (no capability left; a partial write is none).
func TestMigrationRefusesAHeldLeaseWhenTheRuntimeIdChanges(t *testing.T) {
	user, root, home := legacyMac(t, `, "infisical": {}`)
	held := filepath.Join(home, "sources", "flow", "leases", "lease-1")
	writeSentinels(t, map[string]string{
		held: "LEASE-CAPABILITY",
		filepath.Join(home, "sources", "flow", "leases", ".partial-3"): "PART",
	})
	quietMac(t, nil, "NEW-CORE-BUS")
	hostName = func() (string, error) { return "mac-mini.local", nil }
	before := snapshotTree(t, root, home)
	migration := Migration{User: user, Source: "flow", SourceToken: "NEW-SOURCE", Registered: true}
	_, err := MigrateCredentials(migration)
	if err == nil || !strings.Contains(err.Error(), held) || !strings.Contains(err.Error(), `polls as "mac-mini", after the migration as "mini"`) {
		t.Fatalf("not refused naming the held lease and both ids: %v", err)
	}
	if after := snapshotTree(t, root, home); !mapsEqual(before, after) {
		t.Errorf("a refusal changed files")
	}
	if _, err = MigrateCredentials(Migration{User: user, Registered: true, DryRun: true}); err == nil || !strings.Contains(err.Error(), held) {
		t.Errorf("a dry run without the new credentials (before the rotation) does not name the held lease: %v", err)
	}

	if err = os.Remove(held); err != nil {
		t.Fatal(err)
	}
	if _, err = MigrateCredentials(migration); err != nil {
		t.Fatalf("refused once the lease was reported: %v", err)
	}
	if machine := readJSON(t, filepath.Join(root, "machine.json")); machine["credentials"] != "root" {
		t.Errorf("not marked: %v", machine)
	}
	if _, err = os.Lstat(filepath.Join(home, "sources", "flow", "leases")); !os.IsNotExist(err) {
		t.Errorf("the home's lease folder is left: %v", err)
	}
}

// TestMigrationOfAStaticMacKeepsItsRuntimeId: a Mac whose credentials are the core secret's (not
// registered through Control, as the mini) polls as its host name before and after the migration,
// so a held lease does not stop it: it renews and reports after the restart.
func TestMigrationOfAStaticMacKeepsItsRuntimeId(t *testing.T) {
	user, root, home := legacyMac(t, `, "infisical": {}`)
	writeSentinels(t, map[string]string{
		filepath.Join(home, "sources", "flow", "leases", "lease-1"): "LEASE-CAPABILITY",
		filepath.Join(home, "work", "w-legacy.json"):                legacyRunningRecord,
	})
	quietMac(t, nil, "NEW-CORE-BUS")
	hostName = func() (string, error) { return "mac-mini.local", nil }
	if _, err := MigrateCredentials(Migration{User: user, Source: "flow", SourceToken: "NEW-SOURCE"}); err != nil {
		t.Fatalf("refused though the runtime id stays the host name: %v", err)
	}
	if _, err := os.Stat(filepath.Join(root, "sources", "flow", "leases", "lease-1")); err != nil {
		t.Errorf("the held lease's capability was not moved into the root")
	}
}

// Work records as AtlasRuntime.Work.Store writes them (WorkRecord.encode, then JSON.encode!),
// produced once by the model's writer: a lease of the flow source granted without a capability
// (before work_source 0.7.0) whose attempt runs, and one whose attempt ended and is quiescent.
const (
	legacyRunningRecord = `{"attempts":[{"attempt":1,"quiescent":false,"state":"running","timestamps":{"received_at":"2026-11-30T10:00:00Z","running_at":"2026-11-30T10:00:00Z"}}],"client":"source:flow","client_key":"lease-legacy","format_version":1,"idempotency_key":"lease-legacy","request":{"cost_class":"standard","instructions":"Do the thing.","profile":"deep_coding","title":"Fix it","workspace":{"branch":"b","kind":"repository","url":"https://example.test/r.git"}},"revision":3,"sequence":7,"work_id":"w-legacy"}`
	settledRecord       = `{"attempts":[{"attempt":1,"quiescent":true,"state":"completed","timestamps":{"ended_at":"2026-11-30T10:00:00Z","received_at":"2026-11-30T10:00:00Z","running_at":"2026-11-30T10:00:00Z"}}],"client":"source:flow","client_key":"lease-done","format_version":1,"idempotency_key":"lease-done","request":{"cost_class":"standard","instructions":"Do the thing.","profile":"deep_coding","title":"Fix it","workspace":{"branch":"b","kind":"repository","url":"https://example.test/r.git"}},"revision":3,"sequence":7,"work_id":"w-done"}`
)

// TestMigrationRefusesAnUnsettledLegacyHoldingWhenTheRuntimeIdChanges: a lease granted without a
// capability is held only in the Work store; while its work has an unsettled attempt the
// migration refuses an identity change naming it, changing nothing (a dry run too). A settled
// holding, a local source's work, a temporary write and the index are none.
func TestMigrationRefusesAnUnsettledLegacyHoldingWhenTheRuntimeIdChanges(t *testing.T) {
	user, root, home := legacyMac(t, `, "infisical": {}`)
	legacy := filepath.Join(home, "work", "w-legacy.json")
	local := strings.NewReplacer(`"source:flow"`, `"source:local"`, "w-legacy", "w-local").Replace(legacyRunningRecord)
	writeSentinels(t, map[string]string{
		legacy: legacyRunningRecord,
		filepath.Join(home, "work", "w-done.json"):    settledRecord,
		filepath.Join(home, "work", "w-local.json"):   local,
		filepath.Join(home, "work", "w-new.json.tmp"): "{",
		filepath.Join(home, "work", "index.json"):     `{"format_version":1,"records":[]}`,
	})
	quietMac(t, nil, "NEW-CORE-BUS")
	hostName = func() (string, error) { return "mac-mini.local", nil }
	before := snapshotTree(t, root, home)
	_, err := MigrateCredentials(Migration{User: user, Source: "flow", SourceToken: "NEW-SOURCE", Registered: true})
	if err == nil || !strings.Contains(err.Error(), legacy+" (lease lease-legacy of source:flow)") || !strings.Contains(err.Error(), "1 lease(s)") {
		t.Fatalf("not refused naming only the unsettled holding: %v", err)
	}
	if after := snapshotTree(t, root, home); !mapsEqual(before, after) {
		t.Errorf("a refusal changed files")
	}
	if _, err = MigrateCredentials(Migration{User: user, Registered: true, DryRun: true}); err == nil || !strings.Contains(err.Error(), legacy) {
		t.Errorf("a dry run before the rotation does not name the holding: %v", err)
	}

	hostName = func() (string, error) { return "mini.local", nil }
	if _, err = MigrateCredentials(Migration{User: user, Source: "flow", SourceToken: "NEW-SOURCE", Registered: true, DryRun: true}); err != nil {
		t.Errorf("refused without an identity change: %v", err)
	}
}

// TestMigrationRefusesARecentlySettledLeaseWhenTheRuntimeIdChanges: a settled, capability-less lease
// may not be reported yet (the store keeps no mark of the report): while its record was written
// within the hour the migration refuses an identity change naming it and when to retry; once its
// record is 2 h old (its lease gone at Flow under any id) it goes on.
func TestMigrationRefusesARecentlySettledLeaseWhenTheRuntimeIdChanges(t *testing.T) {
	user, root, home := legacyMac(t, `, "infisical": {}`)
	done := filepath.Join(home, "work", "w-done.json")
	writeSentinels(t, map[string]string{done: settledRecord})
	quietMac(t, nil, "NEW-CORE-BUS")
	hostName = func() (string, error) { return "mac-mini.local", nil }
	written := time.Now().Add(-10 * time.Minute).Truncate(time.Second)
	if err := os.Chtimes(done, written, written); err != nil {
		t.Fatal(err)
	}
	before := snapshotTree(t, root, home)
	migration := Migration{User: user, Source: "flow", SourceToken: "NEW-SOURCE", Registered: true}
	_, err := MigrateCredentials(migration)
	until := written.Add(time.Hour).Format(time.RFC3339)
	if err == nil || !strings.Contains(err.Error(), done+" (lease lease-done of source:flow)") || !strings.Contains(err.Error(), "or wait until "+until) {
		t.Fatalf("not refused naming the recent lease and when to retry (%s): %v", until, err)
	}
	if after := snapshotTree(t, root, home); !mapsEqual(before, after) {
		t.Errorf("a refusal changed files")
	}

	old := time.Now().Add(-2 * time.Hour)
	if err = os.Chtimes(done, old, old); err != nil {
		t.Fatal(err)
	}
	if _, err = MigrateCredentials(migration); err != nil {
		t.Fatalf("refused a lease settled 2 h ago: %v", err)
	}
	if machine := readJSON(t, filepath.Join(root, "machine.json")); machine["credentials"] != "root" {
		t.Errorf("not marked: %v", machine)
	}
}

// TestMigrationRefusesAnUnreadableWorkRecordWhenTheRuntimeIdChanges: a record the guard cannot read
// (as Store.load would refuse it) could hold a lease, so the migration refuses, naming it.
func TestMigrationRefusesAnUnreadableWorkRecordWhenTheRuntimeIdChanges(t *testing.T) {
	user, _, home := legacyMac(t, `, "infisical": {}`)
	broken := filepath.Join(home, "work", "w-x.json")
	writeSentinels(t, map[string]string{broken: strings.Replace(legacyRunningRecord, `"format_version":1`, `"format_version":2`, 1)})
	quietMac(t, nil, "NEW-CORE-BUS")
	hostName = func() (string, error) { return "mac-mini.local", nil }
	if _, err := MigrateCredentials(Migration{User: user, Registered: true, DryRun: true}); err == nil || !strings.Contains(err.Error(), broken) {
		t.Fatalf("not refused naming the unreadable record: %v", err)
	}
}

// TestMigrationComparesTheRuntimeIdWithTheInstallsTarget: the install writes its own machine into
// machine.json and server.json after the migration, so the id after is the target's (when the
// credentials are registered then), not the old server.json's. A legacy capability-less holding
// refuses a change of it, and only a change: the cases that keep the id go on.
func TestMigrationComparesTheRuntimeIdWithTheInstallsTarget(t *testing.T) {
	cases := []struct {
		name, host, target, machineFields string
		noServer, registered, refused     bool
	}{
		{name: "mini to new-mac, registered", host: "mini.local", target: "new-mac", registered: true, refused: true},
		{name: "no server.json: the host name to new-mac", host: "mac-mini.local", target: "new-mac", noServer: true, registered: true, refused: true},
		{name: "no server.json: the host name kept as the target", host: "mac-mini.local", target: "mac-mini", noServer: true, registered: true},
		{name: "mini kept as the target", host: "mini.local", target: "mini", registered: true},
		{name: "no target: server.json's mini", host: "mini.local", registered: true},
		{name: "not registered: the host name before and after", host: "mac-mini.local", target: "new-mac"},
		{name: "marked and registered: server.json's mini kept", host: "mac-mini.local", target: "mini", registered: true,
			machineFields: `, "credentials": "root", "bus": {"registered": true}`},
		{name: "marked and registered: mini to new-mac", host: "mac-mini.local", target: "new-mac", registered: true, refused: true,
			machineFields: `, "credentials": "root", "bus": {"registered": true}`},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			user, root, home := legacyMac(t, c.machineFields)
			legacy := filepath.Join(home, "work", "w-legacy.json")
			writeSentinels(t, map[string]string{legacy: legacyRunningRecord})
			if c.noServer {
				if err := os.Remove(filepath.Join(home, "server.json")); err != nil {
					t.Fatal(err)
				}
			}
			quietMac(t, nil, "NEW-CORE-BUS")
			hostName = func() (string, error) { return c.host, nil }
			before := snapshotTree(t, root, home)
			_, err := MigrateCredentials(Migration{User: user, Source: "flow", SourceToken: "NEW-SOURCE", BusToken: "NEW-BUS",
				Machine: c.target, Registered: c.registered, DryRun: true})
			switch {
			case c.refused && (err == nil || !strings.Contains(err.Error(), legacy)):
				t.Errorf("not refused naming the legacy holding: %v", err)
			case !c.refused && err != nil:
				t.Errorf("refused though the runtime id stays: %v", err)
			}
			if after := snapshotTree(t, root, home); !mapsEqual(before, after) {
				t.Errorf("changed files")
			}
		})
	}
}

// TestCheckIdentityOnAMarkedMac: the install's guard on a Mac installed from Control already
// (marked, its credentials registered, polling as server.json's mini): another machine changes the
// runtime id, refused while a legacy capability-less holding exists, changing nothing; the same
// machine does not change it; with nothing held the change is answered, not refused. The home is
// machine.json's when none is given.
func TestCheckIdentityOnAMarkedMac(t *testing.T) {
	user, root, home := legacyMac(t, `, "credentials": "root", "bus": {"registered": true}`)
	legacy := filepath.Join(home, "work", "w-legacy.json")
	writeSentinels(t, map[string]string{legacy: legacyRunningRecord})
	quietMac(t, nil, "NEW-CORE-BUS")
	hostName = func() (string, error) { return "mac-mini.local", nil }
	before := snapshotTree(t, root, home)
	_, err := CheckIdentity(Migration{User: user, Machine: "new-mac", Registered: true})
	if err == nil || !strings.Contains(err.Error(), legacy) || !strings.Contains(err.Error(), `polls as "mini", after the migration as "new-mac"`) {
		t.Fatalf("not refused naming the holding and both ids: %v", err)
	}
	if after := snapshotTree(t, root, home); !mapsEqual(before, after) {
		t.Errorf("the check changed files")
	}

	result, err := CheckIdentity(Migration{User: user, Machine: "mini", Registered: true})
	if err != nil || result["changes"] != false || result["polls_as"] != "mini" || result["runtime_home"] != home {
		t.Errorf("the same machine: %v %v", result, err)
	}

	if err = os.Remove(legacy); err != nil {
		t.Fatal(err)
	}
	result, err = CheckIdentity(Migration{User: user, Home: home, Machine: "new-mac", Registered: true})
	if err != nil || result["changes"] != true || result["polls_as_after"] != "new-mac" {
		t.Errorf("nothing held: %v %v", result, err)
	}
}

// TestCheckIdentityFollowsTheInstallsRegistration: the id after follows the registration the
// install gives (Registered), never machine.json's flag now, which it may rewrite. A marked,
// registered Mac polls as mini; installed again unregistered (its Bus token lost, the core secret's
// instead) it polls as its host name, so a legacy capability-less holding refuses that, and
// registered still it goes on. The id before is the Runtime's own: as the host name when
// machine.json registers another home, or is not marked.
func TestCheckIdentityFollowsTheInstallsRegistration(t *testing.T) {
	registered := `, "credentials": "root", "bus": {"registered": true}`
	cases := []struct {
		name, machineFields string
		registered, refused bool
	}{
		{name: "marked, registered, installed unregistered", machineFields: registered, refused: true},
		{name: "marked, registered, installed registered", machineFields: registered, registered: true},
		{name: "registered but not marked, installed unregistered", machineFields: `, "bus": {"registered": true}`},
		{name: "not marked, installed registered", machineFields: `, "infisical": {}`, registered: true, refused: true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			user, root, home := legacyMac(t, c.machineFields)
			legacy := filepath.Join(home, "work", "w-legacy.json")
			writeSentinels(t, map[string]string{legacy: legacyRunningRecord})
			quietMac(t, nil, "NEW-CORE-BUS")
			hostName = func() (string, error) { return "mac-mini.local", nil }
			before := snapshotTree(t, root, home)
			result, err := CheckIdentity(Migration{User: user, Machine: "mini", Registered: c.registered})
			switch {
			case c.refused && (err == nil || !strings.Contains(err.Error(), legacy)):
				t.Errorf("not refused naming the holding: %v %v", result, err)
			case !c.refused && (err != nil || result["changes"] != false):
				t.Errorf("the id changes: %v %v", result, err)
			}
			if after := snapshotTree(t, root, home); !mapsEqual(before, after) {
				t.Errorf("the check changed files")
			}
		})
	}

	t.Run("machine.json registers another home", func(t *testing.T) {
		user, _, home := legacyMac(t, registered)
		other := filepath.Join(filepath.Dir(home), "other")
		writeSentinels(t, map[string]string{filepath.Join(other, "server.json"): `{"machine":"mini"}`})
		quietMac(t, nil, "NEW-CORE-BUS")
		hostName = func() (string, error) { return "mac-mini.local", nil }
		result, err := CheckIdentity(Migration{User: user, Home: other, Machine: "mini", Registered: false})
		if err != nil || result["polls_as"] != "mac-mini" || result["changes"] != false {
			t.Errorf("another home polls as the host name: %v %v", result, err)
		}
	})
}

// TestMigrationWithARegisteredBusTokenWritesItIntoTheRoot: a Bus token registered through Control
// (bus.registered) found in the home under any name server.json gives it is exposed: the new one given
// to the run goes into the root, the old file leaves the home.
func TestMigrationWithARegisteredBusTokenWritesItIntoTheRoot(t *testing.T) {
	user, root, home := legacyMac(t, `, "bus": {"host": "core.example.ts.net", "port": 7594, "tls": true, "registered": true}`)
	writeSentinels(t, map[string]string{
		filepath.Join(home, "server.json"): `{"environment":"test","host":"core.example.ts.net","port":7594,"machine":"mini","token_file":"keys/bus","workers":["w1"],"tls":true}`,
		filepath.Join(home, "keys", "bus"): "OLD-REGISTERED-BUS",
	})
	quietMac(t, nil, "")
	if _, err := MigrateCredentials(Migration{User: user, Source: "flow", SourceToken: "NEW-SOURCE", BusToken: "NEW-BUS"}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(filepath.Join(home, "keys", "bus")); !os.IsNotExist(err) {
		t.Errorf("server.json's token_file is still in the home: %v", err)
	}
	if data, err := os.ReadFile(filepath.Join(root, "bus.token")); err != nil || string(data) != "NEW-BUS" {
		t.Errorf("the root's bus.token: %q %v", data, err)
	}
}

// TestMigrationRefusesWithoutANewCredential: each exposed credential needs a new value that was never
// in the home; a refusal changes nothing (no root token, the home's files kept, no mark).
func TestMigrationRefusesWithoutANewCredential(t *testing.T) {
	for _, test := range []struct {
		name, machine, coreBus, extra string
		migration                     Migration
		why                           string
	}{
		{"no new source credential", `, "infisical": {}`, "NEW-CORE-BUS", "", Migration{}, "give the work source flow a new credential"},
		{"the source credential in the home again", `, "infisical": {}`, "NEW-CORE-BUS", "",
			Migration{Source: "flow", SourceToken: "OLD-SOURCE-TOKEN"}, "is the one in"},
		{"the core secret's Bus token not replaced", `, "infisical": {}`, "OLD-BUS-TOKEN", "",
			Migration{Source: "flow", SourceToken: "NEW-SOURCE"}, "is the one in"},
		{"the core secret unreadable", `, "infisical": {}`, "", "",
			Migration{Source: "flow", SourceToken: "NEW-SOURCE"}, "replace ATLAS_BUS_LINK_TOKEN in Infisical and the core secret first"},
		{"a registered Bus token not given", `, "bus": {"registered": true}`, "", "",
			Migration{Source: "flow", SourceToken: "NEW-SOURCE"}, "give the new one registered through Control"},
		{"the new Bus token is the source's old one", `, "bus": {"registered": true}`, "", "",
			Migration{Source: "flow", SourceToken: "NEW-SOURCE", BusToken: "OLD-SOURCE-TOKEN"}, "is the one in"},
		{"a second source's token", `, "infisical": {}`, "NEW-CORE-BUS", "other",
			Migration{Source: "flow", SourceToken: "NEW-SOURCE"}, "give the work source other a new credential"},
	} {
		t.Run(test.name, func(t *testing.T) {
			user, root, home := legacyMac(t, test.machine)
			if test.extra != "" {
				writeSentinels(t, map[string]string{filepath.Join(home, "sources", test.extra, "token"): "OTHER-TOKEN"})
			}
			quietMac(t, nil, test.coreBus)
			before := snapshotTree(t, root, home)
			test.migration.User = user
			_, err := MigrateCredentials(test.migration)
			if err == nil || !strings.Contains(err.Error(), test.why) || !strings.Contains(err.Error(), "nothing changed") {
				t.Fatalf("migration: %v, want a refusal saying %q", err, test.why)
			}
			if strings.Contains(err.Error(), "OLD-") || strings.Contains(err.Error(), "NEW-") {
				t.Errorf("the refusal shows a token: %v", err)
			}
			if after := snapshotTree(t, root, home); !mapsEqual(before, after) {
				t.Errorf("a refused migration changed files: %v", after)
			}
		})
	}
}

// TestMigrationRefusesWhileAnythingOfARuntimeRuns: while the launch agent is loaded, a service
// start, stop or update holds the home's lock, or any process of this user belongs to a Runtime of any
// home (its service VM, an atlas-runtime executable, a descendant of one, a process naming the home,
// a turn's process left in the group of a leader the home's process.json records, its leader gone),
// the migration refuses and changes nothing. A process of another user, the migration's own ancestors
// (the install command names the home) and a group leader that only reuses a recorded pid do not count.
func TestMigrationRefusesWhileAnythingOfARuntimeRuns(t *testing.T) {
	uid, self := os.Getuid(), os.Getpid()
	now := time.Now().Truncate(time.Second)
	listing := func(home string, extra ...listedProcess) []listedProcess {
		return append([]listedProcess{
			{pid: 1, ppid: 0, pgid: 1, uid: 0, started: now, command: "/sbin/launchd"},
			{pid: 50, ppid: 1, pgid: 50, uid: uid, started: now, command: "/bin/zsh install-macos.sh --runtime-home " + home},
			{pid: self, ppid: 50, pgid: 50, uid: uid, started: now, command: "/Users/u/.local/bin/atlas-runtime credentials migrate"},
			{pid: 60, ppid: 1, pgid: 60, uid: uid, started: now, command: "/usr/bin/vim notes.txt"},
			{pid: 61, ppid: 1, pgid: 61, uid: uid + 1, started: now, command: "beam.smp -extra /x/platform/atlas_runtime/host/service.exs /other"},
		}, extra...)
	}
	for _, test := range []struct {
		name    string
		extra   func(home string) []listedProcess
		agent   bool
		lock    string
		running bool
	}{
		{name: "nothing runs", extra: func(string) []listedProcess { return nil }},
		{name: "the launch agent is loaded", extra: func(string) []listedProcess { return nil }, agent: true},
		{name: "a service start holds service.lock", extra: func(string) []listedProcess { return nil }, lock: "service.lock"},
		{name: "an update holds update.lock", extra: func(string) []listedProcess { return nil }, lock: "update.lock"},
		{name: "a service of another home", running: true, extra: func(string) []listedProcess {
			return []listedProcess{{pid: 70, ppid: 1, pgid: 70, uid: uid, started: now,
				command: "/opt/erl/beam.smp -- -root /opt/erl -extra -r /r/platform/atlas_runtime/host/boot.exs /r/platform/atlas_runtime/host/service.exs /Users/u/dev-home"}}
		}},
		{name: "a native host and its worker", running: true, extra: func(string) []listedProcess {
			return []listedProcess{
				{pid: 80, ppid: 1, pgid: 80, uid: uid, started: now, command: "/Users/u/.local/share/atlas-runtime/releases/b1/bin/atlas-runtime native-host --execute-assignment codex"},
				{pid: 81, ppid: 80, pgid: 81, uid: uid, started: now, command: "codex exec --cd /Users/u/repo"},
			}
		}},
		{name: "a worker's daemon left by a killed service", running: true, extra: func(string) []listedProcess {
			return []listedProcess{{pid: 91, ppid: 1, pgid: 90, uid: uid, started: now, command: "node server.js"}}
		}},
		{name: "a process naming the home", running: true, extra: func(home string) []listedProcess {
			return []listedProcess{{pid: 95, ppid: 1, pgid: 95, uid: uid, started: now, command: "/usr/bin/tail -f " + home + "/service.log"}}
		}},
		{name: "a group leader reusing a recorded pid", extra: func(string) []listedProcess {
			return []listedProcess{{pid: 90, ppid: 1, pgid: 90, uid: uid, started: now.Add(time.Hour), command: "/bin/zsh"}}
		}},
	} {
		t.Run(test.name, func(t *testing.T) {
			user, root, home := legacyMac(t, `, "infisical": {}`)
			// A turn whose leader, pid 90, was launched an hour before now.
			leader := filepath.Join(home, "turns", "t1", "process.json")
			writeSentinels(t, map[string]string{leader: `{"pid":90,"command":["codex"]}`})
			if err := os.Chtimes(leader, now, now); err != nil {
				t.Fatal(err)
			}
			quietMac(t, listing(home, test.extra(home)...), "NEW-CORE-BUS")
			launchAgentLoaded = func() (bool, error) { return test.agent, nil }
			if test.lock != "" {
				lock, err := os.OpenFile(filepath.Join(home, test.lock), os.O_CREATE|os.O_RDWR, 0600)
				if err != nil {
					t.Fatal(err)
				}
				defer lock.Close()
				if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
					t.Fatal(err)
				}
			}
			before := snapshotTree(t, root, home)
			_, err := MigrateCredentials(Migration{User: user, Source: "flow", SourceToken: "NEW-SOURCE"})
			refused := test.running || test.agent || test.lock != ""
			if !refused {
				if err != nil {
					t.Fatalf("migration refused: %v", err)
				}
				return
			}
			if err == nil {
				t.Fatal("migration ran")
			}
			for want, applies := range map[string]bool{"a Runtime runs on this Mac": test.running, "launchctl bootout": test.agent, test.lock: test.lock != ""} {
				if applies && !strings.Contains(err.Error(), want) {
					t.Errorf("the refusal says no %q: %v", want, err)
				}
			}
			if test.running && (strings.Contains(err.Error(), "pid 50:") || strings.Contains(err.Error(), "pid 60:") || strings.Contains(err.Error(), "pid 61:")) {
				t.Errorf("the refusal counts a process that is no Runtime's: %v", err)
			}
			if after := snapshotTree(t, root, home); !mapsEqual(before, after) {
				t.Errorf("a refused migration changed files")
			}
		})
	}
}

// TestMigrationDryRunChangesNothing.
func TestMigrationDryRunChangesNothing(t *testing.T) {
	user, root, home := legacyMac(t, `, "infisical": {}`)
	quietMac(t, nil, "NEW-CORE-BUS")
	before := snapshotTree(t, root, home)
	result, err := MigrateCredentials(Migration{User: user, Source: "flow", SourceToken: "NEW-SOURCE", DryRun: true})
	if err != nil || result["dry_run"] != true || len(result["removed"].([]string)) != 2 {
		t.Fatalf("dry run: %v %v", result, err)
	}
	if after := snapshotTree(t, root, home); !mapsEqual(before, after) {
		t.Errorf("a dry run changed files")
	}
}

// TestMigrationHomeIsTheRegisteredOne: another home than machine.json's is refused; without
// machine.json the default home is migrated and machine.json registers it, marked.
func TestMigrationHomeIsTheRegisteredOne(t *testing.T) {
	user, _, _ := legacyMac(t, "")
	quietMac(t, nil, "")
	if _, err := MigrateCredentials(Migration{User: user, Home: filepath.Join(user, "other")}); err == nil || !strings.Contains(err.Error(), "migrate that one") {
		t.Errorf("another home: %v", err)
	}
	user = isolatedHome(t)
	defaultHome := filepath.Join(user, defaultRuntimeHome)
	writeSentinels(t, map[string]string{filepath.Join(defaultHome, "sources", "flow", "token"): "OLD"})
	if _, err := MigrateCredentials(Migration{User: user, Source: "flow", SourceToken: "NEW"}); err != nil {
		t.Fatal(err)
	}
	machine := readJSON(t, filepath.Join(user, credentialRoot, "machine.json"))
	if machine["runtime_home"] != defaultHome || machine["credentials"] != "root" {
		t.Errorf("machine.json: %v", machine)
	}
}

// TestProcessTableReadsThisProcess: the real ps listing, parsed, holds this test with its parent,
// group, user, start and command line.
func TestProcessTableReadsThisProcess(t *testing.T) {
	table, err := processTable()
	if err != nil {
		t.Fatal(err)
	}
	index := slices.IndexFunc(table, func(process listedProcess) bool { return process.pid == os.Getpid() })
	if index < 0 {
		t.Fatal("ps does not list this process")
	}
	own := table[index]
	if own.ppid != os.Getppid() || own.uid != os.Getuid() || !strings.Contains(own.command, filepath.Base(os.Args[0])) ||
		time.Since(own.started) < 0 || time.Since(own.started) > time.Hour {
		t.Errorf("this process: %+v", own)
	}
}

func mapsEqual(a, b map[string]string) bool {
	if len(a) != len(b) {
		return false
	}
	for key, value := range a {
		if other, ok := b[key]; !ok || other != value {
			return false
		}
	}
	return true
}
