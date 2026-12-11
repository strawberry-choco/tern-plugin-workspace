# Repository Guidelines

## Project Overview

Tern plugin (`id = "workspace"`, name `Workspaces`) that creates a git worktree for a new branch and opens it as its own Tern session, and offers a Sessions sidebar (a `tern.canvas` pane) that groups every session by repository with the states of its agent tabs. Window-half only: no host half, no server, no build step. It shells out to `git` through `tern.process.run` and persists everything in Tern's plugin key/value store, `tern.kv`.

Source is **Luau** (`.luau`) with Roblox-style type syntax: `--!strict` headers, `export type`, `local x: T? = nil`, if-expressions (`local s = if a then b else c`), `+=`.

## Architecture & Data Flow

Layered: pure domain modules (`config`, `store`, `sidebar`), host ports (`ui`, `session_ops`), application use-cases (`flows/*`), and one window entry that wires them to Tern chrome.

```mermaid
flowchart LR
  Tern[tern.command / files.button / chrome.status / chrome.widget / tern.on / cx.canvas] --> W[window.luau]
  W --> F[lib/flows/create, create-from-branch, delete, switch, attach, configure]
  W --> U[lib/ui]
  W --> SO[lib/session_ops]
  W --> AS[lib/app_state]
  W -->|require| C[lib/config]
  W -->|require| G[lib/git]
  W -->|require| S[lib/store]
  W -->|require| SB[lib/sidebar]
  F --> U
  F --> SO
  F --> AS
  F --> C
  F --> G
  F --> S
  SO --> S
  SO --> AS
  SO --> U
  C -->|tern.kv "config"| KV[(kv.json)]
  S -->|tern.kv "workspaces"| KV
  SO -->|tern.kv "close_session:<sid>"| KV
  C -->|reads| RC[".tern/workspace-config.json"]
  G -->|tern.process.run| Git[git CLI]
  U -->|cx:toast / cx:prompt / cx:pick / chrome.refresh| UI[Tern UI]
```

- **`window.luau`** is wiring only: command registration, chrome renderers, session lifecycle listeners, widget and canvas action dispatch, and the sessions sidebar's `cx.canvas` lifecycle (open/close/follow/discover/refresh, repo resolution and worktree-list caches, unseen marks, group folds/order). It calls the flows; it holds no flow logic.
- **`lib/ui.luau`** is the host port for asking and telling: `toast`, `pick`, `prompt` (the awaitable answer rules — dismissal, a displaced question, a gone window — live here once), `refresh` for chrome, `trim`/`clip`, `new_tab`, `run`, `is_ios`.
- **`lib/app_state.luau`** is the window half's mutable state, one place: `active()`/`set_active` (the workspace the shown session belongs to, `true` when the id changed) and `creating()`/`set_creating` (the branch a create flow is making a worktree for, which chrome shows as `Creating <branch>`). No Tern handles, so nothing expires.
- **`lib/session_ops.luau`** is the host port for sessions, all guarded (they raise): `list`/`current`/`find`/`unique_name`/`create`/`close`/`switch`/`focused_cwd`/`of_pane`, `sync_current` (bind the shown session's workspace, refresh on change), and the close handoff — `request_close` writes kv `close_session:<sid>` for the window that owns the session, `drain_close_requests` closes and clears what this window owns. Sessions belong to the window that made them: `list`/`switch`/`close` never reach another window's session, and another window's pool is "Unknown session" to this one.
- **`lib/flows/*.luau`** are the use-cases, one exported entry each: `create.start`/`create.from_branch`, `delete.start`, `switch.start`/`switch.open`, `attach.open`, `configure.start`. They orchestrate `config`/`git`/`store` through `ui`/`session_ops`/`app_state`, carry no window state and duplicate no host-call guards.
- **`lib/config.luau`** resolves settings and paths: KV `config` table > per-repo `.tern/workspace-config.json` > all-repos KV value > defaults. Also does path math (`trim_path`, `basename`, `dirname`, `normalize_path`, `is_path_inside`) and git ref-name validation.
- **`lib/git.luau`** is the only place that spawns processes: repo root, base-branch resolution, local branch listing, `worktree list/add/remove/prune`, `branch -d/-D`. Every call goes through `run_git`, which wraps `tern.process.run` with `GIT_TIMEOUT_MS = 30000` (and `WORKTREE_TIMEOUT_MS = 300000` for `worktree add`/`remove`, which check out or delete whole trees — an 8.7 GB monorepo worktree took ~22 s to delete) and turns a spawn failure (no `git` on `PATH`, iOS) into a failed result; `worktree_error` words a timed-out `worktree add` around the half-made directory it leaves, and a timed-out `remove` says part of the tree may remain and a retry finishes it.
- **`lib/store.luau`** holds workspace records behind one coherent view of KV `workspaces`: reads go through `tern.kv.get` (which re-reads the file when another VM changed it) with a parsed cache, and every mutation merges the window's own change into what KV holds now before writing, so one window's write can never drop a record another window created or resurrect one it deleted. `store.reload()` only drops the parsed cache.
- **`lib/sidebar.luau`** is the sidebar's pure view builder: `sidebar.build(sessions, worktrees, state) -> (Node, { GroupInfo })` turns `SessionInput` records (name, repository root, agent states, unseen turn results, current/locked/workspace flags) and a per-repository-root map of `WorktreeInput` (path, branch — a worktree no session covers) into one `tern.ui` tree — one headerless `ui.node("card", …)` per repository keyed by repo root: the first body line is an `el` action row keyed by the group key (`actions = { click = "fold" }`) holding a 6-dot drag handle (an `icon "grip"` in a `ws-drag` span keyed `grp-<key>`, carrying `swipe = { up = "order-up", down = "order-down" }` for the sides that have a place — the first group has no up, the last known group no down, and the repository-less group no swipe — so only the handle drags and Tern lifts it), the title, and a trailing fold chevron; a repository with one row draws no head, just that row behind the same handle. Then a `list` of `item` rows: sessions first, keyed `sess-<id>` with `actions.click = "switch"` (the key is what a canvas click names), then one row per uncovered worktree keyed `wt-<id>` by `sidebar.worktree_key(path)` with `actions.click = "open-worktree"` and the path as tooltip; each session row gets one right-aligned status dot as a span: an unseen turn finish (green over red), then waiting for input (amber), then working (blue), in omp-status's fixed colors — `workspace.css` sets them over the view root's `ws-sessions` class (the canvas draws the view root as a plain node, so a `role` there never reaches the region element), along with the dropped card-body indent, the head row, the handle, and the two-space session indent. `state` is the persisted order and folds; the returned `GroupInfo` list is the drawn order, which is what a fold or order action resolves back to a repository. No cx, no processes, no disk.
- **Active workspace and creation state live in `lib/app_state.luau`**: `active_workspace` is resynced by `session_ops.sync_current(cx)` on `window_start`, `focus`, `tab_created`/`tab_closed`, `pane_created`/`pane_closed`, `cwd`, and `session_ended` (a chrome refresh is issued only when the active workspace id changes); `creating_branch` is set by the create flow around `git.create_worktree` and read by the segment and widget renderers. The sidebar adds its own module state: `sidebar_panes` (canvas panes this window feeds — refilled by `discover_sidebar` from `cx.canvas:list()` on every refresh cycle, since canvases persist reloads while window state does not), `sidebar_parked` (the fed canvases currently parked in their session's deck, so following does not open a duplicate), `sidebar_follow` (open in whatever tab the window shows), `sidebar_ratio` (the share of a split a re-open takes), the cwd→repo-root cache, `sidebar_worktrees`/`sidebar_worktrees_at`/`sidebar_worktrees_pending` (per-repo `git worktree list` results, refetched when older than `SIDEBAR_WORKTREE_TTL_MS = 10000` and re-rendering on arrival; a failed refetch keeps the last good list), `sidebar_worktree_rows` (row key → repository root, path and branch for the `open-worktree` click), `sidebar_groups` (the groups the last `build_sidebar_view` drew, in draw order, so a `fold`/`order-up`/`order-down` action's head or handle key maps back to its repository), and the unseen-finish marks — one `unseen:<pane>` kv key per agent pane (`"done"`/`"failed"`), written by `agent_finished` when the pane's session is not the one the window shows, cleared by `agent_state` going `working`, by `pane_closed`, and by `sweep_unseen` on every refresh cycle for the current session's panes; `collect_sidebar` merges them per session, "done" over "failed", and returns the worktrees no session's cwd covers (a remote or missing cwd resolves no group and covers none). Group folds are one kv key per repository (`fold:<root>` = true, the repository-less group as `fold:no-repository`), and the order is kv `group_order`, a list of repository roots; `sidebar_state` reads both for the sessions and worktree groups being drawn, so a fold or a move reaches every window on its next build. A canvas fold is local and never arrives as an action, and a canvas drag reports only the new index of the moved child, so the head's click and the 6-dot handle's up/down swipe are the controls, and a move is one place.
- **Identity**: workspace `id` = first 16 hex chars of `tern.sha256(worktree_path)`; repo keys = `config.trim_path(repo_root)` from `git rev-parse --git-common-dir --show-toplevel`, so subdirectories and linked worktrees of one repo share a settings entry. A worktree git has but no record names is recorded by `attach.open` on its first sidebar click (its branch, or `branch = ""` when detached), so switch and delete can manage it like any workspace the plugin made.

Create flow (`lib/flows/create.luau`), in order: iOS guard → focused pane cwd → `resolve_repo_root` → `prompt` name → validate branch → resolve worktree path (existing recorded workspace at that path switches instead of failing) → `resolve_base_branch` → `create_worktree` → `store.upsert` **before** the session (so an interruption after the worktree exists — a reload losing the callback, a refused session — still leaves a recorded, switchable, deletable workspace) → `sessions:create` with a de-duplicated name → `bind_session` → toast → `layout:new_tab` opens a terminal tab in the session (the first tab follows the user's new-tab preference, which can make it an agent or a chooser, so it is not a usable target) and types `setup_commands` into it (last, so a raise there cannot lose the record).
Delete flow (`lib/flows/delete.luau`, `finalize`): `remove_worktree` (a dirty worktree gets the force picker; a missing one is `worktree prune`) → optional `delete_branch` (a failed `-d` becomes a warning, not a failure) → `session_ops.find` → `store.remove` → `session_ops.close` when this window has the session. Sessions belong to the window that made them — `sessions:list`/`close` only reach this window's pool, and `switch`/`close` by id raise "Unknown session" for another window's — so a session this window never showed is closed by handoff instead: the delete writes kv `close_session:<sid>` = true, and every window's `session_ops.sync_current` closes its own sessions that carry such a key and clears it (one key per session, like the `unseen:<pane>` marks, so windows never clobber each other's requests; a key no window owns stays inert). The toast says the session closes in its own window rather than claiming it already did.
The from-branch variant (`create.from_branch`) replaces the name prompt with a picker over `git.list_branches` output: a branch already checked out in a worktree (git refuses a second one) switches to its recorded workspace or reports the path, any other branch runs the same tail with the branch itself as the base.

## Key Directories

```
plugin.toml         Manifest: id, window entry, stylesheet. No settings keys (Tern rejects unknown keys).
window.luau         Entry: commands, chrome, listeners, sidebar canvas; calls the flows. ~990 lines.
lib/config.luau     Settings precedence (string settings and setup command lists), path helpers, branch validation/slug.
lib/git.luau        All git subprocesses; callback-style, no window handles.
lib/store.luau      Workspace records: coherent KV reads + merge-on-write persistence.
lib/sidebar.luau    Sessions sidebar view builder (pure tern.ui tree).
lib/ui.luau         Host port: toast, pick, prompt, chrome refresh, tabs, trim/clip.
lib/app_state.luau  Window state: active workspace, branch being created.
lib/session_ops.luau Session port: guarded host calls, found/unique names, close handoff, sync.
lib/flows/*.luau    Use-cases: create (start/from_branch), delete, switch, attach, configure.
workspace.css       Styles status segments and the Files pane button.
```
`.agents/skills/` (61 skills), `.claude/skills/` (61 symlinks into `.agents/skills/`), and `skills-lock.json` are local third-party agent tooling: untracked, with `.agents` and `.claude` ignored via `.git/info/exclude` (skills-lock.json is merely untracked). Never edit, reference, or commit them.

## Development Commands

```sh
tern plugin link "$PWD"      # load this checkout; picks up edits on reload
tern plugin list             # manifest parsed + window.luau found; NOT a Luau check
tern plugin types .          # regenerate gitignored tern.d.luau for luau-lsp
tern plugin reload           # or Palette > Reload plugins
STENCIL_LOG=warn,tern::plugin=debug   # surface window load/runtime errors
```

There is no `package.json`, Makefile, CI config, linter, formatter, or test runner. `tern plugin list` is the only automated check, and it does not parse Luau: a change to `window.luau` is verified by reloading and reading the window log (and the failure toast). Run `tern plugin types .` after editing so `luau-lsp` sees current host types.

Debug state lives in `<state>/plugin-data/workspace/kv.json` (`~/Library/Application Support/Tern/plugin-data/workspace/kv.json` on macOS); it is JSON and hand edits take effect on the next read.

## Code Conventions & Common Patterns

- **Errors are values, not exceptions.** Library functions return either `(value, err)` or hand `(value, err, cx)` to a callback; `err` is a user-facing string. `error()`/`assert` are never used. Callers `toast("error", title, err or fallback)`.
- **Every async step is a callback that receives a fresh context**, and stale contexts must be dropped:
  ```lua
  git.resolve_repo_root(cwd, function(repo_root, repo_err, cx1)
      if cx1 == nil then return end          -- window went away; bailing is the contract
      ...
      cx1:prompt({ ... }):next(function(raw, prompt_err, cx2)
          if cx2 == nil or prompt_err ~= nil or raw == nil then return end
  ```
  Keep this shape when adding steps; do not capture the outer `cx`.
- **`pcall` guards only Tern surfaces known to throw** (`cx.sessions:list`, `cx.sessions:current`, `cx.sessions:create`, `cx.sessions:close`, `cx.sessions:switch`, `cx.session:sessions/tabs/panes/tab_of/focused/layout`, `cx.agents:list`, `cx.canvas:open/set/list`, `cx.layout:close`, `tern.kv.get`, `tern.kv.set`, `tern.fs.read`, `tern.json.decode`, `tern.fs.mkdir`). A failed process run is not an exception: check `result.status`, then build the message with `git.error_message`; only a spawn failure raises, which `run_git` absorbs.
- **Chrome renderers are pure and fast.** `tern.chrome.status`/`tern.chrome.widget` callbacks must read only the in-memory store (`store.list()`, `store.get`) — the store comment cites a 4 ms budget — and return plain tables; they never prompt, run git, or hit the filesystem.
- **Naming**: snake_case for functions, locals, and record fields (`repo_root`, `session_name`, `base_branch`); SCREAMING_CASE locals for module constants (`WIDGET_ID`, `KV_KEY`, `GIT_TIMEOUT_MS`, `MAX_CARD_WORKSPACES`); types are PascalCase (`WorkspaceRecord`, `Effective`, `PickItem`). Section comments (`-- Commands`, `-- Status bar segments`, `-- Session lifecycle listeners`) separate blocks in `window.luau`.
- **`cx:prompt`/`cx:pick` return a future**; consume with `:next(fn)` and treat `err ~= nil` or `choice == nil` as cancel. Pick items are `{ id, label, detail?, group?, icon?, current? }`; the destructive pickers (delete, force) list Cancel first and act only on an explicit non-cancel `choice.id`, so an unknown id is a no-op. A list-valued setting is edited by a picker that reopens after each change (`edit_setup_commands`), since `cx:prompt` has a single-line field.
- **Tone/icon/level vocabulary** is a fixed string set: toast levels `"error" | "info" | "success"`; segment/widget tones `"accent" | "muted" | "error" | nil`; icons `"tree" | "trash" | "folder-plus" | "branch" | "sliders" | "folder" | "revert" | "warn" | "x"`.
- **Command ids are namespaced** as `plugin.workspace.<id>` when referenced from segments or widget text (`plugin.workspace.create`, `.switch`, `.delete`); `tern.command` takes the bare `id`. No call site sets `group`, and the host's documented default is the plugin name, which is where the palette group `Workspaces` comes from — a `group` at a call site would be a second convention.
- **Settings semantics that are easy to break**: an empty string is a real per-repo override meaning "auto-detect here" (stored, not deleted), while clearing one setting's entry (`clear_repo_base_branch`, `clear_repo_setup_commands`) drops only that key and leaves the repository's other settings alone. `set_global_location` deletes the KV key when the value equals the default, and `set_global_setup_commands` deletes it for an empty list. Only base branch and setup commands have per-repo setters; location is per-repo only via the repo file or disk edits. `setup_commands` is list-valued with the same three scopes: its list analogue of the empty-string rule is an empty list, which overrides the scopes below it with "run nothing", a value of any other shape (`null`, a number, a table of non-strings) falls through, each entry loses a trailing `;` (the join would make `;;`), and entries past `config.MAX_SETUP_COMMANDS` (32) are dropped.
- **Chrome must be refreshed explicitly** after any change visible to segments/widgets (`tern.chrome.refresh()`); nothing re-renders automatically.

## Important Files

| Path | Role |
| --- | --- |
| `plugin.toml` | Manifest; `window = "window.luau"`, `styles = ["workspace.css"]`, no settings keys |
| `window.luau` | Entry point imported per window: `tern.command` (create/create_from_branch/delete/switch/configure/sidebar), `tern.files.button`, `tern.chrome.status`, `tern.chrome.widget(WIDGET_ID = "workspaces", ...)`, the sessions sidebar's canvas lifecycle (open/close/follow/discover/refresh around `cx.canvas`, plus the repo-root and worktree-list caches), `tern.on("widget_action" | "canvas_action" | "window_start" | "focus" | "tab_created" | "tab_closed" | "pane_created" | "pane_closed" | "cwd" | "session_ended" | "agent_state" | "agent_finished")`; every handler delegates to the flows |
| `lib/ui.luau` | The asking/telling port: `toast`, `pick`, `prompt` (answer rules once), `refresh`, `trim`, `clip`, `new_tab`, `run`, `is_ios` |
| `lib/app_state.luau` | `active()`/`set_active` (`true` when the id changed), `creating()`/`set_creating` (`true` when the branch changed) |
| `lib/session_ops.luau` | Guarded session calls: `list`, `current`, `find` (record id, then name), `unique_name`, `create`, `close`, `switch`, `focused_cwd`, `of_pane`, `sync_current`, and the close handoff `request_close`/`drain_close_requests` |
| `lib/flows/*.luau` | `create.start`/`create.from_branch` (prompt → worktree → session → record → setup commands), `delete.start` (confirm → force on dirty → branch → record → close-or-handoff), `switch.start`/`switch.open`, `attach.open` (record an existing worktree when needed, then `switch.open`; never `git worktree add`), `configure.start` (settings picker, list editor, base branch, location) |
| `lib/config.luau` | `config.DEFAULTS = { location = "~/workspaces" }`, `config.MAX_SETUP_COMMANDS`, `load_for_repo` (with each value's source), `load_global`, the per-repo and global setters and clearers, `setup_command_list`, `validate_branch_name`, `resolve_workspace_dir`, `expand_location` |
| `lib/git.luau` | `run_git` (spawn guard), `resolve_repo_root`, `resolve_base_branch` (auto-detect: `origin/HEAD` → `main` → `master` → `HEAD`), `Worktree` type, `list_worktrees` (porcelain parse for the sidebar; the from-branch list reuses it), `list_branches` (local branches newest-first, with the worktree each is checked out at), `create_worktree`, `worktree_error`, `error_message` (prefers git's `fatal:`/`error:` line: `worktree add` writes progress to stderr first), `remove_worktree` (returns `is_dirty` by matching stderr), `delete_branch` |
| `lib/store.luau` | `WorkspaceRecord` type, `reload/upsert/remove/list/get/count/find_by_session/find_by_cwd/find_by_branch/bind_session/clear_session`; `upsert` keeps `created_at` above every stored record because `tern.now()` is monotonic per process |
| `lib/sidebar.luau` | `SessionInput`/`WorktreeInput`/`AgentState`/`SidebarState`/`GroupInfo` types, `sidebar.build(sessions, worktrees, state) -> (Node, { GroupInfo })`, `sidebar.worktree_key(path)`, `sidebar.UNKNOWN_LABEL`; groups by repo root into cards whose keyed head row folds on click and whose 6-dot handle moves the group on an up/down swipe; a one-row repository draws just its row with the same handle; rows are sessions first (`sess-<id>`, `actions.click = "switch"`) then uncovered worktrees (`wt-<id>`, `actions.click = "open-worktree"`, path as tooltip), patched onto `ui.list` children |
| `workspace.css` | Only styling; segments and Files pane button |
| `tern.d.luau` | Generated, gitignored; regenerate with `tern plugin types .` |

## Runtime/Tooling Preferences

- Host is the **`tern` CLI** (`/Applications/Tern.app/Contents/MacOS/tern`, 0.9.45 in this checkout) — there is no Bun/Node/npm toolchain and none is expected.
- Requires Tern on macOS, Linux, or Windows and `git` on `PATH`. Desktop only: `tern.runtime.os == "ios"` short-circuits the create command with a toast.
- Local disk only: the window runs on the machine in front of the user, so a pane on a remote host yields a remote path that is used verbatim on the local machine.
- Never add a second styling or config convention: settings belong in `tern.kv` under keys `config`/`workspaces`, not in Tern's Settings window (the manifest takes no settings keys and `cx.settings:set` rejects unknown keys).
- Preserve the generated `tern.d.luau` workflow; do not commit it.

## Testing & QA

- No automated tests, no CI, no lint/format config. Do not invent a test harness for a change here; the project's own check is `tern plugin types .` (types parse) followed by reload and log inspection.
- To verify a change: `tern plugin link "$PWD"` once, edit, run `tern plugin reload` (or Palette › Reload plugins) with `STENCIL_LOG=warn,tern::plugin=debug`, then exercise the command in a window and read the toast/log. `tern plugin list` proves only that the manifest parsed.
- A headless `tern serve`/`tern shot` document does not load window plugins — its palette holds no plugin command — so drive a change in a real window opened with `tern --control EP`, then read the panes back with `tern ls --window KEY` and `tern capture --window KEY @focused`. `--dir DIR` only starts a fresh session there, so `cd` the focused pane explicitly first (`tern ctl --control EP run '"cd DIR"'`); in `tern ctl`, `run` and `type` need their text as one quoted argument, while `palette <query>` takes the rest of the line. `tern plugin list` shows the daemon's loaded set and never covers a window entry that failed to load: that error appears only in `~/Library/Logs/Tern/tern.log`. A plugin overlay is driveable through `tern ctl ... state` (its `picker` field carries `mode`, `rows` and the selected row) plus `picker down|up|enter`.
- Since everything is side-effecting on real repositories, QA means driving the flows against a scratch repo: create (new branch and existing branch), create from branch (a free branch, one already checked out in the main worktree — error toast — and one whose workspace already exists — switches), a name collision for the session suffix, delete with a clean worktree, delete with a dirty worktree (the second `--force` prompt), and delete with the branch kept vs deleted.
- The sidebar needs its own drive in that window: toggle it open (a `tern ctl ... shot` layout gives the row rects to `click X Y`), check the repo groups and the current marker, click a row and watch the session switch and the sidebar follow into the new session, switch tabs and watch it open in each, drag the divider and toggle close/open to check the width is kept, click a group head to fold it and watch it reopen on reload (the mark lives in kv `fold:<root>`), check a one-session repository draws as a bare row, hover a row and watch its 6-dot handle appear, swipe a group's handle up/down and watch it follow the pointer and the group keep its place in another window (`group_order`), prompt an agent tab and watch its row go `working` (blue dot), switch away and let the turn finish to watch its row go green, then visit the session and watch the dot retire, and reload the plugin to check the persisted canvas is adopted and fed again (the green mark too — it lives in kv).
- The worktree rows need their own check: a repository with a linked worktree that has no session shows a worktree row under its sessions; clicking it opens a session there and the row becomes that session row, with no `git worktree add`; repeat for a worktree made by hand (no record — the click records it) and for one whose session was closed (the existing record is reused). A branch change made by hand shows within the ten-second worktree-list TTL.
- Regression-sensitive invariants to re-check by hand: settings precedence in `lib/config.luau:291-360`, empty-string-means-auto-detect (and empty-list-means-run-nothing), `store.upsert` ordering, `id` = `sha256(path):sub(1,16)`, that chrome renderers stay disk-free, that `creating_branch` is cleared on every exit of the create flow, and that the sidebar's click handling reads `ev.owner` (not the in-memory pane set, which is empty until the first refresh cycle after a reload).
- Documented failure modes worth consulting before debugging (README "Limits"): configured base branch must exist or creation reports an error instead of falling back; a `git` that cannot be started is reported instead of failing the window; a worktree moved by hand leaves a stale record whose session still opens and whose delete prunes the missing worktree.
