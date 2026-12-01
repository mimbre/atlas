package host

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/eyra/atlas/platform/atlas_runtime/host/snapshot"
	"github.com/eyra/atlas/platform/atlas_runtime/host/workspace"
)

// codexCommand builds the official Codex CLI argv; an empty model keeps Codex's own default.
func codexCommand(executable, workspace, folder, goal string, permissions []string, session, model string) []string {
	// Command sandboxes default to no external network. A network-enabled profile
	// may override this default in permissions, after it in the CLI config order.
	command := append([]string{executable, "exec", "-c", `web_search="disabled"`}, permissions...)
	command = append(command, "--disable", "hooks", "-c", `forced_login_method="chatgpt"`,
		"-c", `approval_policy="never"`, "--color", "never", "--cd", workspace)
	if session != "" {
		command = append(command, "resume")
	}
	if model != "" {
		command = append(command, "--model", model)
	}
	command = append(command, "--json", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check",
		"--output-last-message", filepath.Join(folder, "answer.txt"), "--")
	if session != "" {
		command = append(command, session)
	}
	return append(command, goal)
}

// permissionArguments translates a permission scope into its Codex permission profile;
// scratch is the owned scratch folder and inspector the Runtime executable of a materialized-folder turn,
// home the Runtime home a dedicated-repository turn denies (folder scopes name their own).
func permissionArguments(scope any, scratch, inspector, home string) ([]string, error) {
	fields, _ := scope.(map[string]any)
	switch fields["profile"] {
	case "dedicated-repository":
		return repositoryArguments(fields, home)
	case "materialized-folder":
		user, err := homeDirectory()
		if err != nil {
			return nil, err
		}
		return folderArguments(fields, scratch, user, inspector)
	}
	return nil, errors.New("Unknown permission profile")
}

// repositoryArguments translates a dedicated-repository scope into the Codex permission profile:
// write the repository and its .git, keep .agents, .codex and .aws read-only, deny the Runtime home
// and the Code token as repositoryRuntimeEntries describes, and the runtimeCredentialEntries.
func repositoryArguments(fields map[string]any, home string) ([]string, error) {
	root, ok := fields["root"].(string)
	if !ok {
		return nil, errors.New("Dedicated repository scope requires a root path")
	}
	root = filepath.Clean(root)
	entries := [][2]string{
		{root, "write"}, {filepath.Join(root, ".git"), "write"},
		{filepath.Join(root, ".agents"), "read"}, {filepath.Join(root, ".codex"), "read"}, {filepath.Join(root, ".aws"), "read"},
	}
	denied, err := repositoryRuntimeEntries(home, root)
	if err != nil {
		return nil, err
	}
	credentials, err := runtimeCredentialEntries(home, root)
	if err != nil {
		return nil, err
	}
	denied = append(denied, credentials...)
	arguments, err := profileArguments("atlas_repository", append(entries, denied...),
		`network={enabled=true,domains={"github.com"="allow","api.github.com"="allow"}}`)
	if err != nil {
		return nil, err
	}
	return append(arguments, "-c", "features.network_proxy=true", "-c", `web_search="live"`), nil
}

// sandboxArguments translates a plain --sandbox mode into the permission profile extending the same
// Codex built-in (:read-only or :workspace) that additionally denies the Runtime home, the Code token
// and the runtimeCredentialEntries, without network. A workspace (resolved through symlinks) below the
// home keeps the mode's access to it as the more specific path.
func sandboxArguments(sandbox, workspace, home string) ([]string, error) {
	base, name, access := ":read-only", "atlas_read_only", "read"
	if sandbox == "workspace-write" {
		base, name, access = ":workspace", "atlas_workspace_write", "write"
	}
	workspace, err := resolvePath(workspace)
	if err != nil {
		return nil, err
	}
	denied, err := homeEntries(home, workspace)
	if err != nil {
		return nil, err
	}
	credentials, err := runtimeCredentialEntries(home, workspace)
	if err != nil {
		return nil, err
	}
	denied = append(denied, credentials...)
	if within(home, workspace) {
		denied = append([][2]string{{workspace, access}}, denied...)
	}
	return extendedProfileArguments(name, base, denied, "network={enabled=false}")
}

// homeEntries are the runtimeEntries of a project path, except for the Runtime-chosen work folder
// <home>/workers/work-<work_id> (workspace.RuntimeWorkFolder), whose workFolderRuntimeEntries add the
// chain and sibling denies to the deny on the home whole.
func homeEntries(home, project string) ([][2]string, error) {
	if workspace.RuntimeWorkFolder(home, project) {
		return workFolderRuntimeEntries(home, project)
	}
	return runtimeEntries(home, project)
}

// workFolderHomeNames are the Runtime home entries a profile of the work folder denies by path, even
// when they are absent at launch: the sensitiveHomeNames (the frozen results, the work store and the
// bases among them).
var workFolderHomeNames = slices.Clone(sensitiveHomeNames)

// workFolderRuntimeEntries are the Codex denies of the Runtime home for the work folder
// root = <home>/workers/work-<work_id> (design §3.9 RQ7, I8). Codex lets the more specific path win,
// so the home itself stays denied whole, with the folder (and the record, baseline and scratch) as the
// more specific allows each profile adds: an entry created in the home or in <home>/workers during the
// turn (an atomic mode.json.tmp or availability.json.tmp, a new store) falls under that deny, and
// neither directory can be listed. Designer condition 2's "do not deny the home" is Claude's rule
// (a Claude deny wins over the folder; claudeWorkerSettings). As defence in depth the managed
// repository's chain and sibling rule (repositoryRuntimeEntries) is kept too: every entry existing at
// launch in the home and in <home>/workers off the chain to root, the workFolderHomeNames, the sockets,
// the Code token and, through siblingWorkerGlobs, every other worker directory, one created later
// included. A work folder refuses .git (FolderScopeBeforePreparation), so no Git lstats the denied
// ancestors.
func workFolderRuntimeEntries(home, root string) ([][2]string, error) {
	if !workspace.RuntimeWorkFolder(home, root) {
		return nil, fmt.Errorf("Workspace %s is not a Runtime work folder", root)
	}
	chain, err := repositoryRuntimeEntries(home, root)
	if err != nil {
		return nil, err
	}
	denied := append([][2]string{{home, "none"}}, chain...)
	for _, name := range workFolderHomeNames {
		denied = append(denied, [2]string{filepath.Join(home, name), "none"})
	}
	return denied, nil
}

// workFolderCredentials drops from denied, for the work folder root, a credential location that is the
// Runtime home itself (the default ~/.local/state/atlas-runtime; the home deny already covers it) and refuses
// one that strictly contains the home, as claudeWorkerSettings does.
func workFolderCredentials(home, root string, denied [][2]string) ([][2]string, error) {
	if !workspace.RuntimeWorkFolder(home, root) {
		return denied, nil
	}
	var kept [][2]string
	for _, entry := range denied {
		switch {
		case entry[0] == home:
		case within(entry[0], root):
			return nil, fmt.Errorf("Protected path %s contains %s", entry[0], root)
		default:
			kept = append(kept, entry)
		}
	}
	return kept, nil
}

// runtimeEntries deny the Runtime home and the Code token and its directory, none of which may be the
// project path. A project path below the home or the token directory stays allowed as the more specific
// path; the token file itself stays denied even inside the project.
func runtimeEntries(home, project string) ([][2]string, error) {
	if home == "" || !filepath.IsAbs(home) {
		return nil, errors.New("Runtime home must be an absolute path")
	}
	if project == home {
		return nil, fmt.Errorf("Workspace %s is the Runtime home", project)
	}
	token, err := tokenEntries(home)
	if err != nil {
		return nil, err
	}
	for _, entry := range token {
		if entry[0] == project {
			return nil, fmt.Errorf("Workspace %s is the Code token directory", project)
		}
	}
	sockets, err := socketEntries(home, project)
	if err != nil {
		return nil, err
	}
	return append(append([][2]string{{home, "none"}}, token...), sockets...), nil
}

// runtimeSockets are the Unix sockets the Runtime serves in its home: runtime.sock (guidance and
// the journal) and backend.sock (the work, operations and history contracts; it grants operate).
// Every worker profile denies each by path, beside whatever denies the home itself, so that no
// more specific allow inside the home and no profile that cannot deny the home whole re-opens one.
var runtimeSockets = []string{"runtime.sock", "backend.sock"}

// socketEntries deny the runtimeSockets in home, none of which may contain a project path.
func socketEntries(home string, projects ...string) ([][2]string, error) {
	var denied [][2]string
	for _, name := range runtimeSockets {
		path := filepath.Join(home, name)
		for _, project := range projects {
			if within(path, project) {
				return nil, fmt.Errorf("Workspace %s is inside the Runtime socket %s", project, path)
			}
		}
		denied = append(denied, [2]string{path, "none"})
	}
	return denied, nil
}

// sensitiveHomeNames are the Runtime home entries a profile denies by path when it cannot deny the
// whole home, even when they are absent at launch: the runtimeSockets, the turn records,
// the Code and Server configurations, the backend policy and availability, the daemon log and lock,
// the passes, the snapshot store, the materialization records and the workers' scratch, and:
//   - work: the work core's records, key index and change sequence (work/store.ex);
//   - admissions: the immutable command admissions (execution/command_admissions.ex);
//   - preparations: each folder's preparation request, result and private logs (snapshot/prepare.go);
//   - packets: the frozen review packets and their findings (snapshot/freeze.go, discard.go, findings.go);
//   - submissions: the snapshot-submit records (snapshot/submit.go);
//   - rebinds: the rebind journals and destination backups (snapshot/rebind.go);
//   - frozen: the work core's private frozen results and their blobs (model/contract frozen_result, S5a);
//   - execution-events.json: the durable execution-event outbox (persistence/execution_events.ex);
//   - mode.json: the persisted Runtime mode (model/contract runtime_mode, S2);
//   - clients.json: the loopback TCP clients, their token hashes and rights (backend/clients.ex, S3);
//   - sources: the work sources' credentials and per-source stores, e.g. sources/<name>/token (work
//     acquisition M2, decision F4; reserved until a source joins it);
//   - local-source: the local work source's queue store (sources/local/store.ex, model/contract
//     local_source; work acquisition M2, decision F4);
//   - bases: every client's uploaded base records and the core's import staging (S5c; a base work's
//     folder <home>/workers/work-<work_id> lies in the home, so every profile denies it by path);
//   - server.token: a Bus token kept in the home as server.json's token_file (host/macos/start.sh),
//     denied by name so that a worker started before it is written cannot read it later;
//   - <name>.json.tmp for each <name>.json above, and server.token.tmp: the sibling an atomic write
//     (write <path>.tmp, then rename) fills before the rename, with the whole new content
//     (execution_events.ex and availability.ex write execution-events.json and availability.json so
//     on every change, host/macos/bootstrap.sh server.token). A sibling is not below the denied file,
//     so it is denied by its own path.
//
// Every name the Runtime joins to its home is classified by TestS6HomeCensus
// (runtime_home_census_test.go): a new one fails that test until it is listed here or shown not to be
// a home entry.
var sensitiveHomeNames = append(slices.Clone(runtimeSockets), "turns", "code.json", "server.json",
	"backends.json", "policy.json", "availability.json", "service.log", "service.lock", "passes",
	"snapshots", "materializations", "scratch", "work", "admissions", "preparations", "packets",
	"submissions", "rebinds", "frozen", "execution-events.json", "mode.json", "clients.json", "sources", "local-source", "bases",
	"update.json", "update.lock", "update.log", "server.token",
	"code.json.tmp", "server.json.tmp", "backends.json.tmp", "policy.json.tmp", "availability.json.tmp",
	"execution-events.json.tmp", "mode.json.tmp", "clients.json.tmp", "update.json.tmp", "update.lock.tmp", "update.log.tmp",
	"server.token.tmp")

// repositoryRuntimeEntries are the runtimeEntries of a Codex dedicated repository. Codex cannot even
// lstat below a denied directory, and Git lstats every ancestor of its worktree, so a Runtime home or
// Code token directory that contains the repository (a managed one) is not denied whole. Instead every
// entry existing at launch in it and in each directory down to the repository is denied unless it is
// on that ancestor chain, together with the Code token and, in the home, the sensitiveHomeNames.
// Below <home>/workers, siblingWorkerGlobs also deny every other worker directory, including one
// created after launch. Other entries created in the chain directories after launch are not covered.
func repositoryRuntimeEntries(home, root string) ([][2]string, error) {
	entries, err := runtimeEntries(home, root)
	if err != nil {
		return nil, err
	}
	var denied [][2]string
	for _, entry := range entries {
		if !within(entry[0], root) {
			denied = append(denied, entry)
			continue
		}
		siblings, err := offChainEntries(entry[0], root)
		if err != nil {
			return nil, err
		}
		denied = append(denied, siblings...)
	}
	if within(home, root) {
		for _, name := range sensitiveHomeNames {
			path := filepath.Join(home, name)
			if within(path, root) {
				return nil, fmt.Errorf("Repository %s is inside the Runtime home's %s", root, path)
			}
			denied = append(denied, [2]string{path, "none"})
		}
		globs, err := siblingWorkerGlobs(home, root)
		if err != nil {
			return nil, err
		}
		denied = append(denied, globs...)
	}
	return denied, nil
}

// siblingWorkerGlobs are the Codex deny-read glob patterns of every <home>/workers entry except the
// worker directory containing root, so a sibling worker created during the turn is denied too: Codex
// renders glob entries as Seatbelt regex rules, which are checked at access time. A glob cannot
// exclude one name, so for the name c1…cn the patterns are [!c1]*, c1…c(k-1)[!ck]* for each k, each
// proper prefix exactly as c1…c(k-1)[ck], and c1…cn[!/]*; none matches the own worker directory or
// workers itself, which Git must lstat. Each pattern also gets /** in case * does not cross /.
func siblingWorkerGlobs(home, root string) ([][2]string, error) {
	workers := filepath.Join(home, "workers")
	if !within(workers, root) || root == workers {
		return nil, nil
	}
	name := strings.SplitN(strings.TrimPrefix(root, workers+"/"), "/", 2)[0]
	for _, c := range name {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_' || c == '.') {
			return nil, fmt.Errorf("Worker directory %s cannot be excluded by a Codex deny-read glob", filepath.Join(workers, name))
		}
	}
	// The literal home part: glob metacharacters become one-character classes.
	var prefix strings.Builder
	for _, c := range workers {
		switch c {
		case '\\':
			return nil, fmt.Errorf("Runtime home %s cannot be written as a Codex deny-read glob", home)
		case '*', '?', '[', ']', '{', '}':
			prefix.WriteString("[" + string(c) + "]")
		default:
			prefix.WriteRune(c)
		}
	}
	base := prefix.String() + "/"
	patterns := []string{base + "[!" + name[:1] + "]*"}
	for k := 1; k < len(name); k++ {
		patterns = append(patterns, base+name[:k]+"[!"+name[k:k+1]+"]*", base+name[:k-1]+"["+name[k-1:k]+"]")
	}
	patterns = append(patterns, base+name+"[!/]*")
	var globs [][2]string
	for _, pattern := range patterns {
		globs = append(globs, [2]string{pattern, "none"}, [2]string{pattern + "/**", "none"})
	}
	return globs, nil
}

// offChainEntries deny every existing entry of top and of each directory below it down to root that is
// not itself on the path from top to root. A directory that does not exist yet has no entries.
func offChainEntries(top, root string) ([][2]string, error) {
	var denied [][2]string
	for directory := top; directory != root; {
		next := filepath.Join(directory, strings.SplitN(strings.TrimPrefix(root, directory+"/"), "/", 2)[0])
		children, err := os.ReadDir(directory)
		if errors.Is(err, os.ErrNotExist) {
			break
		} else if err != nil {
			return nil, err
		}
		for _, child := range children {
			if path := filepath.Join(directory, child.Name()); path != next {
				denied = append(denied, [2]string{path, "none"})
			}
		}
		directory = next
	}
	return denied, nil
}

// credentialRoot is the Runtime install's configuration directory, relative to the user home: its
// machine.json and scripts and the Runtime's long-lived credentials, such as the Bus token bus.token
// (host/macos). Every worker profile of every Runtime home denies it (runtimeCredentialEntries).
const credentialRoot = ".config/atlas-runtime"

// defaultRuntimeHome is the Runtime home without ATLAS_RUNTIME_HOME, relative to the user home.
const defaultRuntimeHome = ".local/state/atlas-runtime"

// credentialPaths are the user's known credential and control locations, relative to the user home.
var credentialPaths = []string{".codex", ".config/gh", ".ssh", ".aws", ".docker", "Library/Keychains", ".git-credentials",
	".config/git", ".netrc", ".claude", ".claude.json", defaultRuntimeHome, credentialRoot, ".gitconfig", ".erlang.cookie"}

// registeredRuntimeHome is the runtime_home that the install registers in <credentialRoot>/machine.json
// below user (host/macos/bootstrap.sh), resolved, or empty without that file. Another Runtime's home is
// denied to a worker only when it is the default or this registered home: homes register nowhere else.
func registeredRuntimeHome(user string) (string, error) {
	data, err := os.ReadFile(filepath.Join(user, credentialRoot, "machine.json"))
	if errors.Is(err, os.ErrNotExist) {
		return "", nil
	} else if err != nil {
		return "", err
	}
	var machine struct {
		RuntimeHome string `json:"runtime_home"`
	}
	if json.Unmarshal(data, &machine) != nil || !filepath.IsAbs(machine.RuntimeHome) {
		return "", errors.New("Runtime install machine.json must name an absolute runtime_home")
	}
	return resolvePath(machine.RuntimeHome)
}

// runtimeCredentialEntries are what a dedicated-repository or plain profile denies beside its own
// Runtime home (folder profiles deny them as credentialPaths and in deniedEntries): the credential root,
// the default Runtime home and the registeredRuntimeHome, resolved below the user home. One that is
// home is left to the profile's own home rule; one that contains a project path refuses the launch.
func runtimeCredentialEntries(home string, projects ...string) ([][2]string, error) {
	user, err := homeDirectory()
	if err == nil {
		user, err = resolvePath(user)
	}
	if err != nil {
		return nil, err
	}
	registered, err := registeredRuntimeHome(user)
	if err != nil {
		return nil, err
	}
	paths := []string{filepath.Join(user, credentialRoot), filepath.Join(user, defaultRuntimeHome)}
	if registered != "" {
		paths = append(paths, registered)
	}
	var denied [][2]string
	for _, path := range paths {
		if path, err = resolvePath(path); err != nil {
			return nil, err
		}
		if path == home || slices.Contains(denied, [2]string{path, "none"}) {
			continue
		}
		for _, project := range projects {
			if within(path, project) {
				return nil, fmt.Errorf("Protected path %s contains %s", path, project)
			}
		}
		denied = append(denied, [2]string{path, "none"})
	}
	return denied, nil
}

// homeReadNames are the toolchain locations, relative to the user home, that materialized-folder
// workers may read in their otherwise denied home: asdf (the shims' targets) and its fallback
// .tool-versions, Mix archives and the Hex package cache, the Go module cache, which
// GOMODCACHE does not redirect, and the tools folder ~/.cache/atlas: the pinned tools a
// repository's checks need (rela for Atlas), installed once per machine outside the sandbox.
var homeReadNames = []string{".asdf", ".tool-versions", ".hex", ".mix", "go/pkg/mod", ".cache/atlas"}

// homeReadable are the paths a materialized-folder worker may read inside the denied user home:
// each PATH directory and each homeReadNames entry, resolved through symlinks. Paths outside user,
// user itself, and paths inside a denied or writable path are left out, so a re-allow never
// re-opens a denied path; a denied path inside a re-allowed one stays denied as the more specific rule.
func homeReadable(user string, denied, writable []string) ([]string, error) {
	covered := append(slices.Clone(denied), writable...)
	candidates := filepath.SplitList(os.Getenv("PATH"))
	for _, name := range homeReadNames {
		candidates = append(candidates, filepath.Join(user, name))
	}
	var readable []string
	for _, candidate := range candidates {
		if !filepath.IsAbs(candidate) {
			continue
		}
		path, err := resolvePath(candidate)
		if err != nil {
			return nil, err
		}
		if path == user || !within(user, path) || slices.Contains(readable, path) ||
			slices.ContainsFunc(covered, func(other string) bool { return within(other, path) }) {
			continue
		}
		readable = append(readable, path)
	}
	return readable, nil
}

// folderArguments translates a materialized-folder scope into the Codex permission profile:
// write only the folder and scratch, deny the user home except the homeReadable toolchain paths
// (read-only), read only the snapshot record and baseline, deny Git metadata, the Runtime home,
// the Code token, user credentials under user and the registered Runtime home (deniedEntries), loopback networking only: the network proxy
// allows no domain, so external connections fail. Unix-domain sockets bind and connect only
// inside scratch. Workers may read (and so execute) the inspector even inside a denied path.
//
// A read-only folder (ReadOnlyFolder, IS-Atlas-20) reads the folder instead of writing it, so only the
// scratch is written (its build goes there, MIX_BUILD_ROOT).
func folderArguments(scope map[string]any, scratch, user, inspector string) ([]string, error) {
	root, _ := scope["root"].(string)
	if ReadOnlyFolder(scope) {
		return workerArguments("atlas_read_only_folder", scope, [][2]string{{root, "read"}}, scratch, user, inspector)
	}
	return workerArguments("atlas_folder", scope, [][2]string{{root, "write"}}, scratch, user, inspector)
}

// workerArguments renders the Codex profile name of a worker whose project paths are the entries project;
// everything else is the materialized-folder profile described at folderArguments.
func workerArguments(name string, scope map[string]any, project [][2]string, scratch, user, inspector string) ([]string, error) {
	root, _ := scope["root"].(string)
	home, _ := scope["home"].(string)
	record, _ := scope["record"].(string)
	baseline, _ := scope["baseline"].(string)
	repositories, _ := scope["repositories"].([]any)
	if root == "" || home == "" || record == "" || baseline == "" || len(repositories) == 0 || scratch == "" || inspector == "" {
		return nil, errors.New("Materialized folder scope is incomplete")
	}
	var paths, writable []string
	for _, entry := range project {
		if paths = append(paths, entry[0]); entry[1] == "write" {
			writable = append(writable, entry[0])
		}
	}
	if err := writableInspector(inspector, append(writable, scratch)...); err != nil {
		return nil, err
	}
	user, err := resolvePath(user)
	if err != nil {
		return nil, err
	}
	socketDenies, err := socketEntries(home, append(slices.Clone(paths), scratch)...)
	if err != nil {
		return nil, err
	}
	homeDenies := slices.Concat([][2]string{{home, "none"}}, socketDenies)
	if workspace.RuntimeWorkFolder(home, root) {
		if homeDenies, err = workFolderRuntimeEntries(home, root); err != nil {
			return nil, err
		}
	}
	entries := slices.Concat(project, [][2]string{{scratch, "write"}, {user, "none"}}, homeDenies,
		[][2]string{{record, "read"}, {baseline, "read"}, {filepath.Join(root, ".git"), "none"}})
	// Status, diff and submit of a prepared folder read its minimal result, never its diagnostics.
	for _, file := range []string{snapshot.RebindMarker(home, root), snapshot.PreparationResult(home, root)} {
		if _, err := os.Lstat(file); err == nil {
			entries = append(entries, [2]string{file, "read"})
		} else if !errors.Is(err, os.ErrNotExist) {
			return nil, err
		}
	}
	for _, repository := range repositories {
		path, ok := repository.(string)
		if !ok {
			return nil, errors.New("Materialized folder scope is incomplete")
		}
		entries = append(entries, repositoryGitEntries(root, path)...)
	}
	denied, err := deniedEntries(home, user, nil, append(slices.Clone(paths), scratch)...)
	if err != nil {
		return nil, err
	}
	if denied, err = workFolderCredentials(home, root, denied); err != nil {
		return nil, err
	}
	var none []string
	for _, entry := range append(slices.Clone(entries), denied...) {
		if entry[1] == "none" && entry[0] != user {
			none = append(none, entry[0])
		}
	}
	readable, err := homeReadable(user, none, append(slices.Clone(paths), scratch))
	if err != nil {
		return nil, err
	}
	for _, path := range readable {
		entries = append(entries, [2]string{path, "read"})
	}
	// The credential denies come last; as more specific paths they win inside a re-allowed toolchain path.
	entries = append(entries, denied...)
	// Seatbelt lets a specific file read win inside a denied directory; grant only the inspector itself.
	for _, entry := range entries {
		if entry[1] == "none" && within(entry[0], inspector) {
			entries = append(entries, [2]string{inspector, "read"})
			break
		}
	}
	sockets, err := json.Marshal(scratch)
	if err != nil {
		return nil, err
	}
	arguments, err := profileArguments(name, entries,
		"network={enabled=true,allow_local_binding=true,unix_sockets={"+string(sockets)+`="allow"}}`)
	if err != nil {
		return nil, err
	}
	// Native web search is separate from command networking; loopback-only workers
	// must not be offered it, including when resuming an existing conversation.
	return append(arguments, "-c", "features.network_proxy=true", "-c", `web_search="disabled"`), nil
}

// repositoryGitNames are the entries of a repository's own Git directory an agent may read but never
// write: its configuration and its hooks, which name commands Git runs.
var repositoryGitNames = []string{"config", "hooks"}

// repositoryGitEntries are a folder worker's entries for the Git directory of its repository at path
// (relative to root). A repository's own .git is the agent's (IS-Atlas-14): it lies in the writable
// folder, so the agent may stage and commit there (index, objects, refs), while its configuration and
// hooks stay read-only. The Runtime takes the result from the folder's files through a Git directory
// of its own, never this one. A repository that is the folder itself keeps the folder's .git denied.
func repositoryGitEntries(root, path string) [][2]string {
	git := filepath.Join(root, path, ".git")
	if git == filepath.Join(root, ".git") {
		return [][2]string{{git, "none"}}
	}
	var entries [][2]string
	for _, name := range repositoryGitNames {
		entries = append(entries, [2]string{filepath.Join(git, name), "read"})
	}
	return entries
}

// setupProfile names the Codex permission profile of a folder preparation.
const setupProfile = "atlas_setup"

// setupArguments translates a materialized-folder scope into the Codex permission profile of its
// preparation: write only the writable outputs and the owned scratch, keep the rest of the folder
// read-only, deny Git metadata, the Runtime home (its records and diagnostics included), the Code
// token, the worker credential paths, the registered Runtime home and ~/.npmrc. With network an npm-ci reaches only the public npm
// registry through Codex's network proxy; without, an npm-run has no network at all.
func setupArguments(scope map[string]any, writable []string, scratch, user string, network bool) ([]string, error) {
	root, _ := scope["root"].(string)
	home, _ := scope["home"].(string)
	repositories, _ := scope["repositories"].([]any)
	if root == "" || home == "" || len(repositories) == 0 || len(writable) == 0 || scratch == "" {
		return nil, errors.New("Materialized folder scope is incomplete")
	}
	var entries [][2]string
	for _, output := range writable {
		if !within(root, output) || output == root {
			return nil, errors.New("Materialized folder scope is incomplete")
		}
		entries = append(entries, [2]string{output, "write"})
	}
	homeDenies := [][2]string{{home, "none"}}
	if workspace.RuntimeWorkFolder(home, root) {
		var err error
		if homeDenies, err = workFolderRuntimeEntries(home, root); err != nil {
			return nil, err
		}
		// The rest of the folder stays readable as the more specific path inside the denied home.
		homeDenies = append([][2]string{{root, "read"}}, homeDenies...)
	}
	entries = append(append(append(entries, [2]string{scratch, "write"}), homeDenies...), [2]string{filepath.Join(root, ".git"), "none"})
	for _, repository := range repositories {
		path, ok := repository.(string)
		if !ok {
			return nil, errors.New("Materialized folder scope is incomplete")
		}
		entries = append(entries, [2]string{filepath.Join(root, path, ".git"), "none"})
	}
	denied, err := deniedEntries(home, user, []string{".npmrc"}, append(slices.Clone(writable), scratch)...)
	if err != nil {
		return nil, err
	}
	if denied, err = workFolderCredentials(home, root, denied); err != nil {
		return nil, err
	}
	if !network {
		return profileArguments(setupProfile, append(entries, denied...), "network={enabled=false}")
	}
	arguments, err := profileArguments(setupProfile, append(entries, denied...), `network={enabled=true,domains={"`+snapshot.NPMRegistry+`"="allow"}}`)
	if err != nil {
		return nil, err
	}
	return append(arguments, "-c", "features.network_proxy=true"), nil
}

// tokenEntries are the Code token and its directory, which may contain none of writable.
func tokenEntries(home string, writable ...string) ([][2]string, error) {
	token, err := codeToken(home)
	if err != nil || token == "" {
		return nil, err
	}
	directory := filepath.Dir(token)
	for _, path := range writable {
		if path == directory || strings.HasPrefix(path, directory+"/") {
			return nil, fmt.Errorf("Code token directory %s contains %s", directory, path)
		}
	}
	return [][2]string{{token, "none"}, {directory, "none"}}, nil
}

// deniedEntries are the tokenEntries and the user's credential paths plus extra (relative to user),
// CODEX_HOME and the registeredRuntimeHome, resolved through symlinks.
func deniedEntries(home, user string, extra []string, writable ...string) ([][2]string, error) {
	entries, err := tokenEntries(home, writable...)
	if err != nil {
		return nil, err
	}
	credentials := []string{}
	for _, name := range append(slices.Clone(credentialPaths), extra...) {
		credentials = append(credentials, filepath.Join(user, name))
	}
	// Codex authentication lives in CODEX_HOME when it is set.
	if codexHome := os.Getenv("CODEX_HOME"); codexHome != "" {
		credentials = append(credentials, codexHome)
	}
	registered, err := registeredRuntimeHome(user)
	if err != nil {
		return nil, err
	}
	if registered != "" {
		credentials = append(credentials, registered)
	}
	for _, credential := range credentials {
		path, err := resolvePath(credential)
		if err != nil {
			return nil, err
		}
		entries = append(entries, [2]string{path, "none"})
	}
	return entries, nil
}

// profileArguments renders filesystem entries and a network table as one named Codex permission profile.
func profileArguments(name string, entries [][2]string, network string) ([]string, error) {
	return extendedProfileArguments(name, ":read-only", entries, network)
}

// extendedProfileArguments is profileArguments extending the Codex built-in profile base.
func extendedProfileArguments(name, base string, entries [][2]string, network string) ([]string, error) {
	access := map[string]string{}
	var paths []string
	for _, entry := range entries {
		if previous, seen := access[entry[0]]; seen {
			if previous != entry[1] {
				return nil, fmt.Errorf("Materialized folder permission path %s is both %s and %s", entry[0], previous, entry[1])
			}
			continue
		}
		access[entry[0]] = entry[1]
		key, err := json.Marshal(entry[0])
		if err != nil {
			return nil, err
		}
		paths = append(paths, string(key)+`="`+entry[1]+`"`)
	}
	// One TOML table preserves quoted path keys; dotted CLI override keys do not.
	profile := `permissions={` + name + `={extends="` + base + `",filesystem={` + strings.Join(paths, ",") + `},` + network + `}}`
	return []string{"-c", `default_permissions="` + name + `"`, "-c", profile}, nil
}

func within(dir, path string) bool { return path == dir || strings.HasPrefix(path, dir+"/") }

// writableInspector refuses a Runtime executable that workers could replace before running it.
func writableInspector(inspector string, writable ...string) error {
	for _, path := range writable {
		if within(path, inspector) {
			return fmt.Errorf("Runtime executable %s is inside worker-writable %s; install atlas-runtime outside the materialized folder and worker temp", inspector, path)
		}
	}
	return nil
}

// codeToken is the resolved token_file of <home>/code.json, or empty when Code is not configured.
func codeToken(home string) (string, error) {
	data, err := os.ReadFile(filepath.Join(home, "code.json"))
	if errors.Is(err, os.ErrNotExist) {
		return "", nil
	} else if err != nil {
		return "", err
	}
	var config struct {
		TokenFile string `json:"token_file"`
	}
	if json.Unmarshal(data, &config) != nil || !filepath.IsAbs(config.TokenFile) {
		return "", errors.New("Runtime code.json must name an absolute token_file")
	}
	return resolvePath(config.TokenFile)
}

// codexProtocol confirms the requested session before any native record is forwarded.
type codexProtocol struct {
	session string
	seen    bool
}

func (protocol *codexProtocol) event(record map[string]any) error {
	if record["type"] == "thread.started" {
		identifier, ok := record["thread_id"].(string)
		if !ok || identifier == "" || (protocol.session != "" && identifier != protocol.session) {
			return errors.New("Codex did not confirm the requested session")
		}
		protocol.seen = true
	}
	return nil
}

func (protocol *codexProtocol) complete(stopped bool) error {
	if protocol.session != "" && !protocol.seen && !stopped {
		return errors.New("Codex resume ended without confirming its session")
	}
	return nil
}
