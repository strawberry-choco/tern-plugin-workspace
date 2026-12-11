# Workspaces for Tern

A Tern plugin that makes a git worktree for a new branch and opens it as its own
Tern session, so each piece of work gets one session and one directory. Deleting
the worktree closes the session and removes the directory from the same menu.

The plugin has no host half. It runs in each Tern window, shells out to `git`
with `tern.process.run`, and keeps its data in Tern's own key/value store for the
plugin. Everything it shows is Tern UI: palette commands, status segments,
the widget bar, a button in the Files pane, and a canvas sidebar with every
session and worktree grouped by repository.

Requirements: Tern on macOS, Linux or Windows, and `git` on `PATH`.

## Install

Link a working copy, so Tern loads it from the checkout and picks up edits on
reload:

```sh
tern plugin link "$PWD"
```

Or install a copy from a git URL once the repository is hosted:

```sh
tern plugin install <git-url>
```

Check the result with `tern plugin list`. A package problem is reported there,
but `ready` only means `plugin.toml` parsed and `window.luau` was found: Luau
errors happen when a window loads the entry. After a reload, a failing window
half shows a toast and a `tern::plugin` line in the log
(`STENCIL_LOG=warn,tern::plugin=debug`).

## Use

Everything lives in one palette group, `Workspaces`:

| Command | Key | What it does |
| --- | --- | --- |
| Create worktree | `ctrl+alt+shift+w` | Asks for a name, makes the worktree, opens the session |
| Create worktree from branch | | Lists the repository's local branches and opens the chosen one as a worktree |
| Delete worktree | | Asks which worktree, confirms, then removes it |
| Switch worktree | | Lists known worktrees and shows the chosen one |
| Configure worktree settings | | Edits the base branch, the setup commands and the worktree location |
| Toggle sessions sidebar | | Opens a session list beside the focused pane, grouped by repository (see below) |

Three more places run the same flows:

- The Files pane header has a `folder-plus` button that creates a worktree from
  the folder the pane shows.
- Status segments show `Workspace` with a plus icon everywhere, and add the
  workspace's branch name plus a `Delete` segment with a trash icon on a
  workspace session. They appear in the `Plugin segments` widget, which needs
  the status line on (Palette › Show status line) and that widget added
  (Palette › Edit widgets…).
- The widget bar offers `workspace/workspaces`, which shows the current
  workspace, creates one when clicked, and lists known workspaces with `Open` and
  `Delete` buttons in its hover card. Add it from Palette › Edit widgets….

The widget is what stands in for a button on Tern's tab bar: the plugin API
exposes text and segments for tabs, not per-tab controls.

## Sessions sidebar

`Toggle sessions sidebar` opens a canvas pane as a right split of the focused
pane: every session in the window under one group per repository (the
repository's name as the group's head, with the fold chevron at its right),
sessions whose repository cannot be resolved under a last `No repository`
group. A repository with a single session draws no head at all: just its row,
with the same drag handle. Click a group's head to fold its sessions away, and
drag the 6-dot handle at the head's left — the only drag area, transparent
until the row is hovered — up or down to move the group one place; the handle
follows the pointer while you drag. The fold and the order live in the
plugin's key-value store, so every window shows them and they survive reloads.
A canvas reports where a dragged card landed but not which card moved, so a drag
moves one place at a time. Each row shows the session's name and, right-aligned,
one status dot in omp-status's fixed colors:
green when an agent turn finished while you were in another session, red when
it failed (green beats red), amber while an agent waits for input, blue while
one works — idle and exited draw nothing. Visiting the session, or its agent's
next turn starting, retires the mark, which survives reloads in the plugin's
key-value store. The session the window shows is the bold one with the tree
icon. Click a row to switch to that session.

Each repository group also lists the worktrees of that repository that no
session covers yet, from `git worktree list`: the worktree rows after the
sessions, labelled with the branch (or the directory name when HEAD is
detached), with the path as their tooltip. Click one to open a session in that
existing directory; the plugin records the worktree if it never made it, and it
never runs `git worktree add`. The list is fetched once per repository and
refreshed every ten seconds, so a worktree made, removed or checked out by hand
joins or leaves the group without a reload. A row disappears as soon as one of
the repository's sessions runs inside that directory.

The sidebar follows the window: switching to a tab without one opens it there
at the width it last had (drag the divider and re-open to change it), and
closing it by hand in one tab leaves the others alone. The pane is a Tern
canvas — it persists reloads and restarts, takes no keyboard input (clicks and
gestures only), and is fed by the window: repository roots are resolved with
`git rev-parse` from each session's first tab's directory, remembered per
directory, and a workspace session answers from the recorded repository
without running git. Parked agent tabs belong to no session while parked, and a
session on a remote host lands in `No repository`, since the plugin resolves
repositories on the machine it runs on.

## Creating a worktree

1. The plugin resolves the git repository from the focused pane's directory, and
   finds the main repository root even when that directory is a subdirectory or
   another linked worktree.
2. It asks for a worktree and branch name, and shows the base branch it will use
   and where that setting came from (`develop · this repo`).
3. It builds the worktree with `git worktree add`, using the existing branch when
   one has that name and `-b` against the base branch when it does not.
4. It creates a Tern session named `<repo>/<branch>` in the new directory and
   records the worktree either way: a session that fails to open still leaves
   the worktree recorded, so it can be switched to or deleted, with the reason in
   the toast. A name already in use gets a ` (2)` suffix.
5. It opens a terminal tab in the new session and types the configured setup
   commands into it, as one line. The session's first tab is whatever the
   user's new-tab preference opens — a shell, an agent chat or a block chooser —
   so the commands get a tab of their own.

The branch name is checked against git's ref rules before anything runs, and the
directory must not already exist. When the computed directory is already a
recorded worktree, the command switches to it instead of failing.

While `git worktree add` runs, the status segment and the widget show
`Creating <branch>`, since that call is the flow's only slow step.

`Create worktree from branch` skips the name prompt: it lists the repository's
local branches, newest first with each branch's tip, and makes the worktree for
the chosen one through those same steps — the same location, session name,
record and setup commands. Git refuses a second worktree for a branch that is
checked out somewhere, so those branches sit in their own group in the list:
picking one switches to the recorded worktree for it, or reports where the
branch is checked out. Remote branches are not listed; fetch or check one out
first.

## Settings

Settings are read from the plugin's own store, not from Tern's Settings window:
a plugin manifest takes no settings keys, and `cx.settings:set` rejects keys Tern
does not know. Edit them with `Configure worktree settings`, which resolves the
repository the focused pane is in and offers both scopes.

| Setting | Scope | Meaning |
| --- | --- | --- |
| Base branch | this repo, then all repos | Branch or ref the new worktree branches from |
| Worktree location | this repo, then all repos | Directory the worktrees are made under |
| Setup commands | this repo, then all repos | Shell lines typed into a terminal tab of the new worktree's session |

The base branch of one repository wins over the value shared by all of them, so a
single repository can follow `develop` while everything else uses `main`.
Clearing a value this repository stores removes just that setting's override —
the repository's other settings stay — and the next scope down applies again.
Setting it to an empty string stores an override that means
auto-detect for that repository, whatever the other scopes name. An empty value
for all repositories means auto-detect everywhere: `origin/HEAD`, then `main`,
then `master`, then `HEAD`. Auto-detect reports an error for a repository with no
commits.

The location accepts `~`, an absolute path, or a path relative to the repository
root, and defaults to `~/workspaces`. The worktree goes to
`<location>/<repo-name>/<branch>`, with each `/` in the branch replaced by `-`.

### Setup commands

`setup_commands` runs shell commands in a terminal tab of the new worktree's
session, so a command that fails cannot fail the creation the way a git hook
can: the list is typed into that tab's shell as one line, which the shell
parses whole before running any of it.

```json
{ "setup_commands": ["pnpm install", "cp ../api/.env .env"] }
```

A single string is one command. Each entry has to be a complete shell line: the
entries are joined with `; `, so a trailing `#` comment would swallow the ones
after it, while `&&` inside one entry skips that entry's own remaining steps when
one fails. A trailing `;` on an entry is dropped, since the join would make `;;`
otherwise. They run once, when the plugin creates the worktree; switching to a
worktree whose session was closed does not run them again. They write into the
worktree, so they leave it dirty, and deleting it then asks for the `--force`
confirmation.

`Configure worktree settings` edits the list for this repository or for every
repository: it lists the lines, `Add command` appends one, picking a line edits
it, `Remove a command` drops one, and `Clear these commands` removes the override
so the next scope applies. A list holds at most 32 lines. For defaults committed
with the repository, write the JSON instead:

### Per-repository file

A repository can commit its own defaults in `.tern/workspace-config.json`:

```json
{ "base_branch": "develop", "location": "../.worktrees", "setup_commands": ["pnpm install"] }
```

It sits below the stored setting for that repository and above the setting shared
by all repositories, so a value set from the palette overrides it, and a
repository without a file falls through to the shared value.

### Where the values live

`tern.kv` keeps them in `<state>/plugin-data/workspace/kv.json`, which on macOS
is `~/Library/Application Support/Tern/plugin-data/workspace/kv.json`:

```json
{
  "config": {
    "base_branch": "main",
    "location": "~/workspaces",
    "setup_commands": ["pnpm install"],
    "repos": { "/Users/me/src/api": { "base_branch": "develop" } }
  },
  "workspaces": {
    "9f2c4b7a1d8e3506": {
      "id": "9f2c4b7a1d8e3506",
      "name": "feat/auth",
      "branch": "feat/auth",
      "path": "/Users/me/workspaces/api/feat-auth",
      "repo_root": "/Users/me/src/api",
      "repo_name": "api",
      "base_branch": "develop",
      "session_name": "api/feat/auth",
      "session_id": 3,
      "created_at": 42
    }
  }
}
```

Repository keys are `git rev-parse` roots, so a subdirectory and every linked
worktree of one repository share an entry. Workspace records are keyed by the
first 16 hex digits of the SHA-256 of the worktree path. `created_at` orders the
list from newest to oldest, and it comes from Tern's monotonic clock, so its
absolute value means nothing. Hand edits take effect at the next read.

## Deleting a worktree

Delete asks first, and the first item in the list is Cancel:

| Choice | Effect |
| --- | --- |
| Cancel | Nothing is touched |
| Delete worktree and session, keep branch | Removes the worktree, closes the session, keeps the git branch |
| Delete worktree, session and branch | The above, then `git branch -D` |

A worktree with uncommitted changes makes `git worktree remove` refuse, and the
plugin then asks once more, naming the directory, before running it with
`--force`, which discards those changes. A branch that git will not delete
leaves the worktree and the session gone and reports the reason in the toast.

## Files

| Path | Contents |
| --- | --- |
| `plugin.toml` | Manifest: id `workspace`, window entry, one style sheet |
| `window.luau` | Commands, chrome registration, the flows, and the sessions sidebar canvas |
| `lib/sidebar.luau` | The sessions sidebar's view: sessions, worktree rows, repositories and status dots as one `tern.ui` tree |
| `lib/config.luau` | Settings, path and branch validation, worktree path resolution |
| `lib/store.luau` | Workspace records, with an in-memory copy for the chrome formatters |
| `lib/git.luau` | `git` calls: repo root, base branch, worktree list/add/remove/prune, branch delete |
| `workspace.css` | Styles the status segments, the Files pane button and the sidebar's status dots |

## Development

Regenerate the type definitions for luau-lsp (the file is gitignored):

```sh
tern plugin types .
```

Then reload with Palette › Reload plugins, or `tern plugin reload`. The window
half runs only inside a window, so a change to `window.luau` is checked by
opening a window and reading the log rather than by `tern plugin list`.

## Limits

- Desktop only. On iOS the create command stops with a toast.
- `git` must be on `PATH`. A `git` that cannot be started stops creation with an
  error toast naming it, before anything is made.
- Local disk only. The window runs on the machine you are sitting at, so a pane
  on a remote host reports a remote directory and the worktree is made from the
  same path on the local machine.
- The base branch must exist in the repository; a configured branch that does not
  is reported, with the scope that named it, instead of falling back.
- The sidebar is a pane in a tab, not window chrome: it follows the window by
  opening one in each tab it shows, and takes clicks only (a Tern canvas has
  no keyboard input). Parking a sidebar stops following in the whole window
  until it is dealt back or closed; `Toggle sessions sidebar` deals a parked
  one back when none is visible, instead of opening a second canvas.
- Two windows on one Tern each feed the sidebar canvas they show, so the
  current-session marker can briefly name the other window's session; the rows
  and statuses themselves agree.
- Records point at a path. Moving or renaming a worktree by hand leaves the
  record stale: the session can still be opened, and delete prunes the missing
  worktree from git's list.
