package host

// The credential migration (IS-Atlas-116): a Mac installed before kept its Runtime's credentials
// in the Runtime home, where a worker of another Runtime home launched before that home was
// registered, or by an older build, does not deny them. MigrateCredentials moves the Runtime to
// the credential root (credentialRoot), which every worker profile of every Runtime home denies by
// path, also before it exists. It is enforced, not advised:
//
//  1. it refuses while anything could read what it moves: the Runtime's launch agent loaded (launchd
//     could start the service meanwhile), a service start, stop or update of the home under way
//     (service.lock, update.lock, held until it returns), or any process of this user that belongs
//     to a Runtime of any home (runtimeProcesses): a worker an older build launched denies no
//     credential root;
//  2. every credential in the home is exposed: each work source's sources/<name>/token and the Bus
//     token server.json names there (or server.token, server.token.tmp). Each must be replaced by a
//     new one given to this run (a source's, a registered Bus token) or, for the core secret's Bus
//     token, the one secret.sh now reads: a value that was in the home is refused, so the exposed
//     ones are no longer the ones the Mac uses. It changes nothing when one is missing;
//  3. it writes the new ones into the root, moves the per-lease capabilities a puller keeps in the
//     home (sources/<name>/leases) to the root where the marked Runtime reads them (a lease still
//     held, finished but not yet reported, renews and reports after the restart), removes every
//     exposed file from the home, points server.json's token_file at the root's bus.token and
//     marks machine.json ("credentials": "root"), after which the Runtime reads its credentials
//     only from the root and an older build finds none in the home to fall back to.
//
// What it cannot do on the Mac is revoke the exposed values where they are admitted (the work source,
// the Bus link): it answers the operator's actions for that (revoke).

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// LaunchAgent is the launch agent that starts the Runtime at login (macos/install.sh).
const LaunchAgent = "com.mimbre.atlas-runtime"

// Migration is one credential migration: the user home whose credential root it migrates to, the
// Runtime home ("" for machine.json's runtime_home, else the default home), the new credentials,
// as the install command gives them (never as arguments), whether the install registers the
// credentials through Control (bootstrap given a registered Bus token marks machine.json's
// bus.registered after it), so that the Runtime then polls as its machine, and that machine: the
// one the install writes into machine.json and server.json after it ("" for server.json's now).
type Migration struct {
	User, Home          string
	Source, SourceToken string
	BusToken, Machine   string
	Registered, DryRun  bool
}

// The migration's view of the Mac, replaced by tests: the processes, whether the launch agent is
// loaded, the core secret's Bus token as secret.sh in the root reads it, the host name and the clock.
var (
	migrationProcesses  = processTable
	launchAgentLoaded   = loadedLaunchAgent
	coreSecretBusToken  = secretBusToken
	hostName            = os.Hostname
	migrationNow        = time.Now
	credentialTokenText = regexp.MustCompile(`^[A-Za-z0-9._~+/=-]+$`)
	// A source's name as Sources.Credential takes it.
	sourceName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`)
)

// exposedCredential is a credential file found in the Runtime home: its path, what it is (a source's
// name, or "" for the Bus token) and the digest of its value.
type exposedCredential struct {
	path, source string
	digest       [32]byte
}

// MigrateCredentials runs migration (see the head of this file) and answers what it did.
func MigrateCredentials(migration Migration) (map[string]any, error) {
	root := filepath.Join(migration.User, credentialRoot)
	machine, err := readMachine(filepath.Join(root, "machine.json"))
	if err != nil {
		return nil, err
	}
	home, err := migrationHome(migration, machine)
	if err != nil {
		return nil, err
	}
	exposed, err := exposedCredentials(home, root)
	if err != nil {
		return nil, err
	}
	// The per-lease capabilities a puller keeps beside an unmarked Mac's source token: each
	// authorizes only its own lease, so they move to the root (where the marked Runtime reads them),
	// not replaced; a lease held but not yet reported still renews and reports after the restart.
	leases, _ := filepath.Glob(filepath.Join(home, "sources", "*", "leases"))
	marked := string(machine["credentials"]) == `"root"`
	if marked && len(exposed) == 0 && len(leases) == 0 && migration.SourceToken == "" && migration.BusToken == "" {
		return map[string]any{"credentials": "root", "runtime_home": home, "migrated": false}, nil
	}
	if err = unsettledUnderNewIdentity(home, machine, migration); err != nil {
		return nil, err
	}
	if err = validNewTokens(migration); err != nil {
		return nil, err
	}
	release, err := quiesce(home, filepath.Join(migration.User, defaultRuntimeHome))
	if err != nil {
		return nil, err
	}
	defer release()
	// Again with nothing of a Runtime running: a lease taken between the check above and the quiesce.
	if err = unsettledUnderNewIdentity(home, machine, migration); err != nil {
		return nil, err
	}
	leases, _ = filepath.Glob(filepath.Join(home, "sources", "*", "leases"))
	writes, err := replacements(migration, machine, root, exposed)
	if err != nil {
		return nil, err
	}
	moves, err := capabilityMoves(root, leases)
	if err != nil {
		return nil, err
	}
	result := map[string]any{"credentials": "root", "runtime_home": home, "migrated": true,
		"written": slices.Sorted(maps.Keys(writes)), "moved": movedPaths(moves),
		"removed": append(exposedPaths(exposed), leases...), "revoke": revocations(machine, exposed)}
	if migration.DryRun {
		result["dry_run"] = true
		return result, nil
	}
	return result, apply(root, home, machine, writes, moves, exposed, leases)
}

// migrationHome is the Runtime home to migrate: the given one, which must be the one machine.json
// registers when it names one, else machine.json's, else the default home.
func migrationHome(migration Migration, machine map[string]json.RawMessage) (string, error) {
	var registered string
	if raw, ok := machine["runtime_home"]; ok {
		if json.Unmarshal(raw, &registered) != nil || !filepath.IsAbs(registered) {
			return "", errors.New("machine.json must name an absolute runtime_home")
		}
	}
	home := migration.Home
	switch {
	case home == "" && registered != "":
		home = registered
	case home == "":
		home = filepath.Join(migration.User, defaultRuntimeHome)
	case !filepath.IsAbs(home):
		return "", errors.New("--runtime-home must be absolute")
	case registered != "" && filepath.Clean(home) != filepath.Clean(registered):
		return "", fmt.Errorf("machine.json registers the Runtime home %s, not %s: migrate that one", registered, home)
	}
	info, err := os.Stat(home)
	if err != nil || !info.IsDir() {
		return "", fmt.Errorf("the Runtime home %s is no directory", home)
	}
	return filepath.Clean(home), nil
}

// readMachine is machine.json's fields, none when there is no such file.
func readMachine(path string) (map[string]json.RawMessage, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return map[string]json.RawMessage{}, nil
	} else if err != nil {
		return nil, err
	}
	machine := map[string]json.RawMessage{}
	if err = json.Unmarshal(data, &machine); err != nil {
		return nil, fmt.Errorf("%s is no JSON object: %w", path, err)
	}
	return machine, nil
}

// exposedCredentials are the credential files in home: each sources/<name>/token, and the Bus token
// files, server.json's token_file when it lies in home, and server.token and server.token.tmp.
func exposedCredentials(home, root string) ([]exposedCredential, error) {
	var found []exposedCredential
	entries, err := os.ReadDir(filepath.Join(home, "sources"))
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	for _, entry := range entries {
		// A source's folder only: the Runtime reads no token below anything else.
		if !entry.IsDir() {
			continue
		}
		if credential, err := exposedFile(filepath.Join(home, "sources", entry.Name(), "token"), entry.Name()); err != nil {
			return nil, err
		} else if credential != nil {
			found = append(found, *credential)
		}
	}
	// server.token and its atomic-write sibling.
	serverToken := filepath.Join(home, "server.token")
	paths := []string{serverToken, serverToken + ".tmp"}
	if named, err := serverTokenFile(home); err != nil {
		return nil, err
	} else if named != "" && within(home, named) && !slices.Contains(paths, named) {
		paths = append(paths, named)
	}
	for _, path := range paths {
		if credential, err := exposedFile(path, ""); err != nil {
			return nil, err
		} else if credential != nil {
			found = append(found, *credential)
		}
	}
	return found, nil
}

// serverTokenFile is the absolute path server.json's token_file names (relative to home), or "".
func serverTokenFile(home string) (string, error) {
	data, err := os.ReadFile(filepath.Join(home, "server.json"))
	if errors.Is(err, os.ErrNotExist) {
		return "", nil
	} else if err != nil {
		return "", err
	}
	var server struct {
		TokenFile string `json:"token_file"`
	}
	if json.Unmarshal(data, &server) != nil || server.TokenFile == "" {
		return "", nil
	}
	if filepath.IsAbs(server.TokenFile) {
		return filepath.Clean(server.TokenFile), nil
	}
	return filepath.Join(home, server.TokenFile), nil
}

// exposedFile is the credential at path, nil when there is none; anything but a regular file there
// is refused: it is no credential the Runtime reads, and the migration does not guess what it is.
func exposedFile(path, source string) (*exposedCredential, error) {
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	} else if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, fmt.Errorf("%s is not a regular file: remove it by hand, then migrate again", path)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return &exposedCredential{path: path, source: source, digest: sha256.Sum256(tokenValue(data))}, nil
}

// tokenValue is a token file's value: its content without one trailing line ending, as the Runtime
// reads it (Sources.Credential; Lifecycle trims).
func tokenValue(data []byte) []byte {
	return bytes.TrimSuffix(bytes.TrimSuffix(data, []byte("\n")), []byte("\r"))
}

func validNewTokens(migration Migration) error {
	if migration.SourceToken != "" {
		if !sourceName.MatchString(migration.Source) || migration.Source == "local" {
			return errors.New("--source must name a work source (not local)")
		}
		if !credentialTokenText.MatchString(migration.SourceToken) {
			return errors.New("ATLAS_WORK_SOURCE_TOKEN holds characters a token does not")
		}
	}
	if migration.BusToken != "" && !credentialTokenText.MatchString(migration.BusToken) {
		return errors.New("ATLAS_BUS_TOKEN holds characters a token does not")
	}
	return nil
}

// replacements are the files to write into root (path to value): each exposed credential's new value,
// which must differ from every exposed one. A source's comes from this run, a registered Bus token too;
// the core secret's Bus token is the one secret.sh reads now, which the core and Infisical hold.
func replacements(migration Migration, machine map[string]json.RawMessage, root string, exposed []exposedCredential) (map[string]string, error) {
	writes := map[string]string{}
	if migration.SourceToken != "" {
		writes[filepath.Join(root, "sources", migration.Source, "token")] = migration.SourceToken
	}
	if migration.BusToken != "" {
		writes[filepath.Join(root, "bus.token")] = migration.BusToken
	}
	var problems []string
	busExposed := false
	for _, credential := range exposed {
		switch {
		case credential.source == "":
			busExposed = true
		case credential.source != migration.Source || migration.SourceToken == "":
			problems = append(problems, fmt.Sprintf("%s: give the work source %s a new credential (ATLAS_WORK_SOURCE_TOKEN with --source %s); a source no longer used: revoke it at its work source, remove it, then migrate again",
				credential.path, credential.source, credential.source))
		}
	}
	candidates := slices.Collect(maps.Values(writes))
	if busExposed && migration.BusToken == "" {
		if registeredBus(machine) {
			problems = append(problems, "the Bus token in the Runtime home: give the new one registered through Control (ATLAS_BUS_TOKEN)")
		} else if value, err := coreSecretBusToken(root); err != nil {
			problems = append(problems, fmt.Sprintf("the Bus token in the Runtime home is the core secret's: replace ATLAS_BUS_LINK_TOKEN in Infisical and the core secret first (secret.sh: %v)", err))
		} else {
			candidates = append(candidates, value)
		}
	}
	for _, value := range candidates {
		digest := sha256.Sum256([]byte(value))
		for _, credential := range exposed {
			if credential.digest == digest {
				problems = append(problems, fmt.Sprintf("a new credential is the one in %s, which workers could read: make a new one", credential.path))
			}
		}
	}
	if len(problems) > 0 {
		return nil, errors.New("credentials not migrated, nothing changed: " + strings.Join(problems, "; "))
	}
	return writes, nil
}

func registeredBus(machine map[string]json.RawMessage) bool {
	var bus struct {
		Registered bool `json:"registered"`
	}
	return json.Unmarshal(machine["bus"], &bus) == nil && bus.Registered
}

// revocations are the operator's actions the migration cannot take: the exposed values stay admitted
// where they were registered until they are revoked there.
func revocations(machine map[string]json.RawMessage, exposed []exposedCredential) []string {
	var name string
	json.Unmarshal(machine["machine"], &name)
	if name == "" {
		name = "<machine>"
	}
	actions := []string{}
	if slices.ContainsFunc(exposed, func(credential exposedCredential) bool { return credential.source != "" }) {
		actions = append(actions, fmt.Sprintf("the work source credential that was in the Runtime home stays admitted until it is revoked: "+
			"installed through Control, make the new one with atlas runtime install --machine %s … --new-credential --revoke-old; "+
			"in the core secret ATLAS_WORK_SOURCE_CREDENTIALS, set the Runtime's token_sha256 to the new token's and deploy", name))
	}
	if slices.ContainsFunc(exposed, func(credential exposedCredential) bool { return credential.source == "" }) {
		actions = append(actions, fmt.Sprintf("the Bus token that was in the Runtime home stays admitted until it is revoked: registered through Control, "+
			"--new-credential --revoke-old as above; in the core secret ATLAS_BUS_LINK_TOKEN, set %s's entry to the new token and deploy", name))
	}
	if _, infisical := machine["infisical"]; infisical && !registeredBus(machine) {
		actions = append(actions, fmt.Sprintf("an older start.sh kept the core secret's Bus token in the Runtime home at each start: replace %s's "+
			"ATLAS_BUS_LINK_TOKEN in Infisical and the core secret", name))
	}
	return actions
}

// quiesce takes the home's service and update locks and refuses while anything of a Runtime runs. The
// locks are held until release: a service start or update of the home waits for the migration.
func quiesce(home, defaultHome string) (func(), error) {
	if loaded, err := launchAgentLoaded(); err != nil {
		return nil, err
	} else if loaded {
		return nil, fmt.Errorf("the launch agent %s is loaded: launchd may start the Runtime during the migration. "+
			"Unload it first (launchctl bootout gui/%d/%s; install.sh loads it again)", LaunchAgent, os.Getuid(), LaunchAgent)
	}
	var locks []*os.File
	release := func() {
		for _, lock := range locks {
			syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
			lock.Close()
		}
	}
	for _, name := range []string{"service.lock", "update.lock"} {
		lock, err := os.OpenFile(filepath.Join(home, name), os.O_CREATE|os.O_RDWR, 0600)
		if err != nil {
			release()
			return nil, err
		}
		locks = append(locks, lock)
		if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
			release()
			return nil, fmt.Errorf("a service start, stop or update of %s holds %s: let it finish", home, name)
		}
	}
	table, err := migrationProcesses()
	if err != nil {
		release()
		return nil, err
	}
	if running := runtimeProcesses(table, os.Getpid(), os.Getuid(), []string{home, defaultHome}); len(running) > 0 {
		release()
		var lines []string
		for _, process := range running[:min(len(running), 10)] {
			// Its start and its end, where a service VM names its home.
			command := process.command
			if len(command) > 160 {
				command = command[:60] + " … " + command[len(command)-100:]
			}
			lines = append(lines, fmt.Sprintf("pid %d: %s", process.pid, command))
		}
		return nil, fmt.Errorf("a Runtime runs on this Mac (%d processes; a worker of an older build can read the credential root): "+
			"drain and stop every Runtime service (atlas-runtime service stop) and wait for its workers to end, then migrate again. %s",
			len(running), strings.Join(lines, "; "))
	}
	return release, nil
}

// apply writes the new credentials into root, moves the lease capabilities, removes the exposed
// files, points server.json at the root's Bus token and marks machine.json, in that order: an
// interruption leaves the home's files to be moved or removed by a second run, never a marked Mac
// with a credential left in its home.
func apply(root, home string, machine map[string]json.RawMessage, writes map[string]string, moves []capabilityMove, exposed []exposedCredential, leases []string) error {
	for _, path := range slices.Sorted(maps.Keys(writes)) {
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			return err
		}
		if err := writePrivate(path, []byte(writes[path])); err != nil {
			return err
		}
	}
	for _, move := range moves {
		if err := move.apply(root); err != nil {
			return err
		}
	}
	for _, credential := range exposed {
		if err := os.Remove(credential.path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	for _, folder := range leases {
		if err := os.RemoveAll(folder); err != nil {
			return err
		}
	}
	if err := pointServerAtRoot(home, root); err != nil {
		return err
	}
	machine["credentials"] = json.RawMessage(`"root"`)
	if _, ok := machine["runtime_home"]; !ok {
		encoded, _ := json.Marshal(home)
		machine["runtime_home"] = encoded
	}
	data, err := json.MarshalIndent(machine, "", "  ")
	if err != nil {
		return err
	}
	if err = os.MkdirAll(root, 0700); err != nil {
		return err
	}
	return writePrivate(filepath.Join(root, "machine.json"), append(data, '\n'))
}

// pointServerAtRoot rewrites server.json's token_file to the root's bus.token unless it names a file
// in the root already; start.sh writes server.json so at each start too.
func pointServerAtRoot(home, root string) error {
	path := filepath.Join(home, "server.json")
	server, err := readMachine(path)
	if err != nil || len(server) == 0 {
		return err
	}
	if named, _ := serverTokenFile(home); named != "" && within(root, named) {
		return nil
	}
	server["token_file"], _ = json.Marshal(filepath.Join(root, "bus.token"))
	data, err := json.Marshal(server)
	if err != nil {
		return err
	}
	return writePrivate(path, append(data, '\n'))
}

// writePrivate writes data to path (mode 0600) through path.tmp and a rename.
func writePrivate(path string, data []byte) error {
	temporary := path + ".tmp"
	os.Remove(temporary)
	if err := os.WriteFile(temporary, data, 0600); err != nil {
		return err
	}
	return os.Rename(temporary, path)
}

func exposedPaths(exposed []exposedCredential) []string {
	paths := []string{}
	for _, credential := range exposed {
		paths = append(paths, credential.path)
	}
	return paths
}

// capabilityMove is one per-lease capability file to move from the home into the root.
type capabilityMove struct{ from, to string }

// leasePartial is the prefix of a capability the Runtime was writing (Capabilities.put): never one
// it reads, so it is removed with its folder, not moved.
const leasePartial = ".partial-"

// capabilityMoves are the capabilities in the home's lease folders (sources/<name>/leases/<file>),
// each to root/sources/<name>/leases/<file>, the file name kept (the sha256 of the lease id), as
// the marked Runtime reads them (Capabilities). Anything but a folder of regular files is refused,
// as is a capability in the root that differs (one equal to it is a move a run before finished).
func capabilityMoves(root string, folders []string) ([]capabilityMove, error) {
	moves := []capabilityMove{}
	for _, folder := range folders {
		if info, err := os.Lstat(folder); err != nil || !info.IsDir() {
			return nil, fmt.Errorf("%s is no folder of lease capabilities (%v): remove it first", folder, err)
		}
		entries, err := os.ReadDir(folder)
		if err != nil {
			return nil, err
		}
		target := filepath.Join(root, "sources", filepath.Base(filepath.Dir(folder)), "leases")
		for _, entry := range entries {
			if strings.HasPrefix(entry.Name(), leasePartial) {
				continue
			}
			move := capabilityMove{filepath.Join(folder, entry.Name()), filepath.Join(target, entry.Name())}
			if err = move.check(root); err != nil {
				return nil, err
			}
			moves = append(moves, move)
		}
	}
	return moves, nil
}

// check refuses a move of anything but a regular file, through anything but folders in the root, or
// onto anything but nothing or a regular file with the same value.
func (move capabilityMove) check(root string) error {
	if info, err := os.Lstat(move.from); err != nil || !info.Mode().IsRegular() {
		return fmt.Errorf("%s is no lease capability file (%v): remove it first", move.from, err)
	}
	for _, folder := range rootFolders(root, filepath.Dir(move.to)) {
		if info, err := os.Lstat(folder); err == nil && !info.IsDir() || err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("%s in the credential root is no folder (%v): resolve it first", folder, err)
		}
	}
	info, err := os.Lstat(move.to)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err == nil && info.Mode().IsRegular() && sameFile(move.from, move.to) {
		return nil
	}
	return fmt.Errorf("lease capability %s conflicts with %s in the credential root: resolve it first", move.from, move.to)
}

// apply writes the capability into the root (mode 0600, whole, each folder from the root down
// 0700 and no symbolic link) and removes it from the home.
func (move capabilityMove) apply(root string) error {
	for _, folder := range rootFolders(root, filepath.Dir(move.to)) {
		if err := os.Mkdir(folder, 0700); err != nil && !errors.Is(err, os.ErrExist) {
			return err
		}
		if info, err := os.Lstat(folder); err != nil || !info.IsDir() {
			return fmt.Errorf("%s in the credential root is no folder (%v)", folder, err)
		}
		if err := os.Chmod(folder, 0700); err != nil {
			return err
		}
	}
	data, err := os.ReadFile(move.from)
	if err != nil {
		return err
	}
	if err = writePrivate(move.to, data); err != nil {
		return err
	}
	return os.Remove(move.from)
}

// rootFolders are root and each folder below it down to folder (which lies in root).
func rootFolders(root, folder string) []string {
	folders := []string{root}
	relative, _ := filepath.Rel(root, folder)
	for _, part := range strings.Split(relative, string(filepath.Separator)) {
		folders = append(folders, filepath.Join(folders[len(folders)-1], part))
	}
	return folders
}

func sameFile(a, b string) bool {
	x, errA := os.ReadFile(a)
	y, errB := os.ReadFile(b)
	return errA == nil && errB == nil && bytes.Equal(x, y)
}

func movedPaths(moves []capabilityMove) []string {
	paths := []string{}
	for _, move := range moves {
		paths = append(paths, move.to)
	}
	return paths
}

// reportWindow is how long after its record was last written a settled lease may still be unreported
// at Flow: a lease outlives its last renewal by at most lease_ttl (900 s) plus grace (120 s), so a
// lease of a Runtime stopped longer ago is gone at Flow under any runtime id.
const reportWindow = time.Hour

// unsettledUnderNewIdentity refuses while the home's puller may still hold a lease and the migration
// changes the runtime id it polls as: Flow fences a lease for any other runtime id than the one it
// was granted to, so the result would be lost. The id before is the one the Runtime polls as now,
// as service.exs decides it: server.json's machine when the credentials are in the root for this
// home (machine.json marked, naming this home: Credential.place is :root) and registered through
// Control (machine.json's bus.registered: Credential.registered?), else the host name, also
// without a server.json. The id after is the one it polls as once the install is done: the target
// machine (migration.Machine, else server.json's) when migration.Registered says the credentials
// are registered then, else the host name; never machine.json's flag now, which the install may
// rewrite. A lease the puller
// holds is one whose capability it keeps (Capabilities, removed once the lease is no longer live)
// or, with or without a capability (a lease granted before work_source 0.7.0 has none), one the
// Work store still holds unsettled (workHoldings). A settled one may not be reported yet: the
// store keeps no mark of the report, so a work source's record written within reportWindow is
// refused too. The operator resumes the Runtime until they are reported (or waits), then migrates.
func unsettledUnderNewIdentity(home string, machine map[string]json.RawMessage, migration Migration) error {
	before, after, err := runtimeIDs(home, machine, migration)
	if err != nil || before == after {
		return err
	}
	return leasesHeld(home, before, after)
}

// runtimeIDs are the runtime id the Runtime in home polls as now and the one it polls as once the
// install is done (see unsettledUnderNewIdentity).
func runtimeIDs(home string, machine map[string]json.RawMessage, migration Migration) (before, after string, err error) {
	server, err := readMachine(filepath.Join(home, "server.json"))
	if err != nil {
		return "", "", err
	}
	host, err := hostName()
	if err != nil {
		return "", "", err
	}
	host, _, _ = strings.Cut(host, ".")
	var current string
	if json.Unmarshal(server["machine"], &current) != nil {
		current = ""
	}
	var registeredHome string
	json.Unmarshal(machine["runtime_home"], &registeredHome)
	root := string(machine["credentials"]) == `"root"` && registeredHome != "" && filepath.Clean(registeredHome) == filepath.Clean(home)
	target := migration.Machine
	if target == "" {
		target = current
	}
	return pollingAs(current, host, root && registeredBus(machine)), pollingAs(target, host, migration.Registered), nil
}

// leasesHeld refuses while the Runtime in home may still hold a lease, which the change of its
// runtime id from before to after would fence.
func leasesHeld(home, before, after string) error {
	held, _ := filepath.Glob(filepath.Join(home, "sources", "*", "leases", "*"))
	held = slices.DeleteFunc(held, func(path string) bool { return strings.HasPrefix(filepath.Base(path), leasePartial) })
	works, err := workHoldings(home, migrationNow().Add(-reportWindow))
	if err != nil {
		return err
	}
	if held = append(held, works.unsettled...); len(held) > 0 {
		return fmt.Errorf("the Runtime still holds %d lease(s) (%s) and polls as %q, after the migration as %q, for which Flow fences them: start it again on its current credentials (service start, then service drain) until they are reported (no capability file left, every attempt of these works ended), then stop it and migrate (or install) again",
			len(held), strings.Join(held, ", "), before, after)
	}
	if len(works.recent) > 0 {
		return fmt.Errorf("the Runtime polls as %q, after the migration as %q, for which Flow fences a lease granted before, and %d lease(s) ended within the last hour may not be reported yet (%s): start the Runtime on its current credentials until it reported them, or wait until %s",
			before, after, len(works.recent), strings.Join(works.recent, ", "), works.last.Add(reportWindow).Format(time.RFC3339))
	}
	return nil
}

// CheckIdentity is the identity guard of migration alone, for an install on any Mac (marked or
// not) before it rewrites machine.json and server.json: it answers the runtime id the Runtime in
// the home (migration.Home, else machine.json's runtime_home, else the default home) polls as now
// and after the install (to migration.Machine, registered or not), and refuses while a lease the
// change would fence may still be held (unsettledUnderNewIdentity). It changes nothing; whether the
// Runtime runs is the install's to check.
func CheckIdentity(migration Migration) (map[string]any, error) {
	machine, err := readMachine(filepath.Join(migration.User, credentialRoot, "machine.json"))
	if err != nil {
		return nil, err
	}
	home := migration.Home
	if home == "" {
		if json.Unmarshal(machine["runtime_home"], &home) != nil || home == "" {
			home = filepath.Join(migration.User, defaultRuntimeHome)
		}
	}
	if !filepath.IsAbs(home) {
		return nil, errors.New("the Runtime home must be absolute")
	}
	before, after, err := runtimeIDs(home, machine, migration)
	if err != nil {
		return nil, err
	}
	if before != after {
		if err = leasesHeld(home, before, after); err != nil {
			return nil, err
		}
	}
	return map[string]any{"runtime_home": filepath.Clean(home), "polls_as": before, "polls_as_after": after, "changes": before != after}, nil
}

// pollingAs is the runtime id the Runtime polls as (service.exs): its machine on a Mac whose
// credentials are in the root and registered through Control (bus.registered), otherwise the host
// name (:inet.gethostname, the name up to its first dot); also the host name without a machine.
func pollingAs(machine, host string, registered bool) string {
	if registered && machine != "" {
		return machine
	}
	return host
}

// workRecord is what the guard reads of a work record (work/<work_id>.json, AtlasRuntime.Work.Store,
// the model's work_record at format_version 1): its owning client, its client key (a work source's
// lease id) and the state of each attempt.
type workRecord struct {
	FormatVersion int     `json:"format_version"`
	WorkID        string  `json:"work_id"`
	Client        string  `json:"client"`
	ClientKey     *string `json:"client_key"`
	Attempts      []struct {
		State     string `json:"state"`
		Quiescent bool   `json:"quiescent"`
	} `json:"attempts"`
}

// settledAttempt is Queue.settled?: terminal and quiescent.
func settledAttempt(state string, quiescent bool) bool {
	switch state {
	case "completed", "failed", "crashed", "interrupted", "cancelled", "returned":
		return quiescent
	}
	return false
}

// holdings are a work store's leases: those unsettled, those settled whose record was written
// since the cutoff, and the latest such write.
type holdings struct {
	unsettled, recent []string
	last              time.Time
}

// workHoldings are the leases a work source other than local (the CLI's, polled under no runtime
// id) holds in the Work store under home, as Work.holdings names them and the puller adopts them at
// its restart: a record whose client is "source:<name>" and whose client key is the lease id. Each
// is named by its record and lease. A record it cannot read is refused: the Runtime refuses to load
// it too (Store.load).
func workHoldings(home string, cutoff time.Time) (holdings, error) {
	found := holdings{}
	paths, err := filepath.Glob(filepath.Join(home, "work", "*.json"))
	if err != nil {
		return found, err
	}
	for _, path := range paths {
		if filepath.Base(path) == "index.json" {
			continue
		}
		if err = found.add(path, cutoff); err != nil {
			return found, err
		}
	}
	return found, nil
}

// add files the lease the work record at path holds, if any.
func (found *holdings) add(path string, cutoff time.Time) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	var record workRecord
	if err = json.Unmarshal(data, &record); err != nil || record.FormatVersion != 1 {
		return fmt.Errorf("work record %s is unreadable (format_version 1 expected): fix it before migrating", path)
	}
	if !strings.HasPrefix(record.Client, "source:") || record.Client == "source:local" || record.ClientKey == nil || *record.ClientKey == "" {
		return nil
	}
	name := fmt.Sprintf("%s (lease %s of %s)", path, *record.ClientKey, record.Client)
	for _, attempt := range record.Attempts {
		if !settledAttempt(attempt.State, attempt.Quiescent) {
			found.unsettled = append(found.unsettled, name)
			return nil
		}
	}
	if written := info.ModTime(); written.After(cutoff) {
		found.recent = append(found.recent, name)
		if written.After(found.last) {
			found.last = written
		}
	}
	return nil
}

// listedProcess is one process of the ps listing.
type listedProcess struct {
	pid, ppid, pgid, uid int
	started              time.Time
	command              string
}

// processTable lists every process: pid, ppid, pgid, uid, start and command line.
func processTable() ([]listedProcess, error) {
	command := exec.Command("/bin/ps", "-A", "-ww", "-o", "pid=,ppid=,pgid=,uid=,lstart=,command=")
	command.Env = append(os.Environ(), "LC_ALL=C")
	out, err := command.Output()
	if err != nil {
		return nil, fmt.Errorf("/bin/ps: %w", err)
	}
	return parseProcessTable(string(out))
}

func parseProcessTable(listing string) ([]listedProcess, error) {
	var table []listedProcess
	for _, line := range strings.Split(strings.TrimSpace(listing), "\n") {
		fields, rest := leadingFields(line, 9)
		if len(fields) < 9 {
			return nil, fmt.Errorf("/bin/ps line %q", line)
		}
		var process listedProcess
		numbers := []*int{&process.pid, &process.ppid, &process.pgid, &process.uid}
		for index, number := range numbers {
			value, err := strconv.Atoi(fields[index])
			if err != nil {
				return nil, fmt.Errorf("/bin/ps line %q: %w", line, err)
			}
			*number = value
		}
		started, err := time.ParseInLocation("Mon Jan _2 15:04:05 2006", strings.Join(fields[4:9], " "), time.Local)
		if err != nil {
			return nil, fmt.Errorf("/bin/ps line %q: %w", line, err)
		}
		process.started, process.command = started, rest
		table = append(table, process)
	}
	return table, nil
}

// leadingFields splits off the first n space-separated fields of line, and the rest as it is.
func leadingFields(line string, n int) ([]string, string) {
	var fields []string
	rest := strings.TrimLeft(line, " ")
	for len(fields) < n && rest != "" {
		end := strings.IndexByte(rest, ' ')
		if end < 0 {
			end = len(rest)
		}
		fields = append(fields, rest[:end])
		rest = strings.TrimLeft(rest[end:], " ")
	}
	return fields, rest
}

// runtimeProcesses are uid's processes in table that belong to a Runtime of any home, except self: a
// service VM (host/service.exs), an atlas-runtime executable (the CLI, a native host, an update), a
// process whose command line names one of homes, a turn's process (its group led by a leader that
// process.json records in one of homes, as Restart reconciliation reads it), and every descendant of
// one. The command line naming a home and the turn records are left out for self's ancestors (the
// install command that runs the migration names the home too).
func runtimeProcesses(table []listedProcess, self, uid int, homes []string) []listedProcess {
	byPID := map[int]listedProcess{}
	for _, process := range table {
		byPID[process.pid] = process
	}
	ancestors := map[int]bool{}
	for pid := byPID[self].ppid; pid > 1 && !ancestors[pid]; pid = byPID[pid].ppid {
		ancestors[pid] = true
	}
	leaders := turnLeaders(homes)
	turnProcess := func(process listedProcess) bool {
		launched, ok := leaders[process.pgid]
		if !ok {
			return false
		}
		leader, alive := byPID[process.pgid]
		// While its group lives a pid is not reused; a live leader started at the recorded launch.
		return !alive || leader.started.Sub(launched).Abs() <= 5*time.Second
	}
	runtime := map[int]bool{}
	for _, process := range table {
		if process.uid != uid || process.pid == self {
			continue
		}
		first, _, _ := strings.Cut(process.command, " ")
		if strings.Contains(process.command, "/platform/atlas_runtime/host/service.exs") ||
			strings.HasPrefix(filepath.Base(first), "atlas-runtime") ||
			!ancestors[process.pid] && (namesHome(process.command, homes) || turnProcess(process)) {
			runtime[process.pid] = true
		}
	}
	children := map[int][]int{}
	for _, process := range table {
		children[process.ppid] = append(children[process.ppid], process.pid)
	}
	for queue := slices.Sorted(maps.Keys(runtime)); len(queue) > 0; queue = queue[1:] {
		for _, child := range children[queue[0]] {
			if child != self && byPID[child].uid == uid && !runtime[child] {
				runtime[child] = true
				queue = append(queue, child)
			}
		}
	}
	var found []listedProcess
	for _, process := range table {
		if runtime[process.pid] {
			found = append(found, process)
		}
	}
	return found
}

// namesHome reports whether command names one of homes, or a path below one.
func namesHome(command string, homes []string) bool {
	for _, home := range homes {
		for rest := command; ; {
			index := strings.Index(rest, home)
			if index < 0 {
				break
			}
			rest = rest[index+len(home):]
			if rest == "" || rest[0] == '/' || rest[0] == ' ' || rest[0] == '"' || rest[0] == '\'' {
				return true
			}
		}
	}
	return false
}

// turnLeaders are the turn process leaders recorded in homes (<home>/turns/<id>/process.json, written
// by the native host right after it started the leader) and when, as Restart reconciliation reads them.
func turnLeaders(homes []string) map[int]time.Time {
	leaders := map[int]time.Time{}
	for _, home := range homes {
		paths, _ := filepath.Glob(filepath.Join(home, "turns", "*", "process.json"))
		for _, path := range paths {
			data, err := os.ReadFile(path)
			info, statErr := os.Stat(path)
			var record struct {
				PID int `json:"pid"`
			}
			if err == nil && statErr == nil && json.Unmarshal(data, &record) == nil && record.PID > 1 {
				leaders[record.PID] = info.ModTime()
			}
		}
	}
	return leaders
}

// loadedLaunchAgent reports whether LaunchAgent is loaded in this user's GUI domain.
func loadedLaunchAgent() (bool, error) {
	err := exec.Command("/bin/launchctl", "print", fmt.Sprintf("gui/%d/%s", os.Getuid(), LaunchAgent)).Run()
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		return false, nil
	}
	return err == nil, err
}

// secretBusToken is the core secret's Bus token for this machine as root's secret.sh reads it from
// Infisical (start.sh does the same), never printed.
func secretBusToken(root string) (string, error) {
	out, err := exec.Command(filepath.Join(root, "secret.sh"), "ATLAS_BUS_LINK_TOKEN").Output()
	if err != nil {
		return "", err
	}
	value := strings.TrimSpace(string(out))
	if !credentialTokenText.MatchString(value) {
		return "", errors.New("it answers no token")
	}
	return value, nil
}
