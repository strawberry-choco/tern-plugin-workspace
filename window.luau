--!strict

local config = require("./lib/config")
local git = require("./lib/git")
local store = require("./lib/store")
local sidebar = require("./lib/sidebar")
local ui = require("./lib/ui")
local app_state = require("./lib/app_state")
local session_ops = require("./lib/session_ops")
local create_flow = require("./lib/flows/create")
local delete_flow = require("./lib/flows/delete")
local switch_flow = require("./lib/flows/switch")
local attach_flow = require("./lib/flows/attach")
local configure_flow = require("./lib/flows/configure")

type WorkspaceRecord = store.WorkspaceRecord

local WIDGET_ID = "workspaces"
local MAX_CARD_WORKSPACES = 30

local clip = ui.clip

--- Mirrors the shown session's workspace and drains close requests from other
--- windows; the logic itself is session_ops'.
local function sync_current_session(cx: WindowCx): ()
	session_ops.sync_current(cx)
end

local function resolve_active_for_pane(pane: StatusPaneInfo?): WorkspaceRecord?
	local active = app_state.active()
	if active ~= nil then
		return active
	end
	if pane ~= nil and pane.cwd ~= nil and pane.cwd ~= "" then
		return store.find_by_cwd(pane.cwd)
	end
	return nil
end



-- Sessions sidebar: a `tern.canvas` pane this window owns and feeds from window
-- Lua. It groups every session by repository, adds a row for each worktree of
-- that repository no session covers (a click opens its session, no worktree is
-- made), shows a status dot per session — an unseen turn finish (green, red
-- when it failed) over waiting for input (amber) and working (blue) — and
-- switches sessions on a click. The canvas lives in a tab, so `follow_sidebar`
-- opens one in whatever tab the window shows; `lib/sidebar` builds the view
-- itself, pure, and workspace.css sets the dot colors over the view root's
-- class.

local SIDEBAR_TITLE = "Sessions"
local SIDEBAR_ABOUT =
	"Sessions and worktrees grouped by repository, one status dot per session for its agent tabs. Click a session to switch to it, or a worktree to open its session."
local SIDEBAR_DEFAULT_RATIO = 0.22
--- Worktrees can be made, removed or checked out by hand outside the plugin,
--- so a repository's list is refetched when it is this old; the cached rows
--- keep drawing meanwhile.
local SIDEBAR_WORKTREE_TTL_MS = 10000
local SIDEBAR_REFRESH_MS = 60
--- A pane fresh from `cx.canvas:open` is not yet addressable by `cx.canvas:set`
--- (it answers "pane is not a canvas" until the pane registers). The first
--- refresh after that window feeds it; until then it shows the view `open` drew.
local SIDEBAR_SETTLE_MS = 500

-- Canvas panes this window feeds. Canvases persist reloads and restarts while
-- window state does not, so `discover_sidebar` refills this on every cycle.
local sidebar_panes: { [number]: boolean } = {}
-- Which fed canvases are parked in their session's deck. A parked canvas has
-- no tab, so the follow check would otherwise open a second sidebar.
local sidebar_parked: { [number]: boolean } = {}
-- True while the sidebar should open in whatever tab the window shows.
local sidebar_follow = false
-- The share of its split the sidebar last had, so a re-open keeps the width.
local sidebar_ratio: number? = nil
-- cwd -> repository root once git answered; false is a settled "no repository".
local sidebar_repo: { [string]: (string | false)? } = {}
local sidebar_repo_pending: { [string]: boolean } = {}
-- repository root -> its worktrees, fetched for the sidebar's "not a session
-- yet" rows. false is a settled failure, retried after the TTL.
local sidebar_worktrees: { [string]: ({ git.Worktree } | false)? } = {}
local sidebar_worktrees_at: { [string]: number } = {}
local sidebar_worktrees_pending: { [string]: boolean } = {}
-- Row key (`wt-<id>`) -> the directory a click on that row opens.
local sidebar_worktree_rows: { [string]: { repo_root: string, path: string, branch: string? } } = {}
-- When each pane's canvas opened, to skip the first `set` on a fresh pane.
local sidebar_opened_at: { [number]: number } = {}
local sidebar_refresh_due = false
-- The groups the last view drew, in draw order: a canvas action names a group
-- head by its key, and this maps it back to the repository the user acted on.
local sidebar_groups: { sidebar.GroupInfo } = {}

local refresh_sidebar: (cx: WindowCx) -> ()
local discover_sidebar: (cx: WindowCx) -> ()

--- The repository a directory belongs to, for grouping: a recorded workspace
--- answers from the store, a directory git already answered comes from the
--- cache, and an unknown one starts `git rev-parse`, the sidebar re-rendering
--- when it lands. nil keeps the session ungrouped until then.
local function resolve_sidebar_repo(cwd: string): string?
	local cached = sidebar_repo[cwd]
	if cached ~= nil then
		if cached == false then
			return nil
		end
		return cached
	end
	local rec = store.find_by_cwd(cwd)
	if rec ~= nil then
		sidebar_repo[cwd] = rec.repo_root
		return rec.repo_root
	end
	if sidebar_repo_pending[cwd] then
		return nil
	end
	sidebar_repo_pending[cwd] = true
	git.resolve_repo_root(cwd, function(repo_root: string?, _repo_err: string?, cx1: WindowCx?)
		sidebar_repo_pending[cwd] = nil
		sidebar_repo[cwd] = if repo_root ~= nil then repo_root else false
		if cx1 ~= nil then
			refresh_sidebar(cx1)
		end
	end)
	return nil
end

--- Worktrees of one repository from a cache that refetches once it is older
--- than `SIDEBAR_WORKTREE_TTL_MS`; the cached list keeps drawing meanwhile, and
--- the answer re-renders the sidebar. nil while nothing is known yet.
local function cached_worktrees(repo_root: string): { git.Worktree }?
	local cached = sidebar_worktrees[repo_root]
	local fresh = cached ~= nil
		and tern.now() - (sidebar_worktrees_at[repo_root] or 0) < SIDEBAR_WORKTREE_TTL_MS
	if not fresh and not sidebar_worktrees_pending[repo_root] then
		sidebar_worktrees_pending[repo_root] = true
		git.list_worktrees(repo_root, function(worktrees, worktree_err, cx1)
			sidebar_worktrees_pending[repo_root] = nil
			sidebar_worktrees_at[repo_root] = tern.now()
			if worktrees == nil then
				-- A failed refetch keeps the last good list; the first failure
				-- settles to "none" so the next frame does not retry.
				if sidebar_worktrees[repo_root] == nil then
					sidebar_worktrees[repo_root] = false
				end
				tern.log.warn("workspace: worktree list failed", repo_root, tostring(worktree_err))
				return
			end
			sidebar_worktrees[repo_root] = worktrees
			if cx1 ~= nil then
				refresh_sidebar(cx1)
			end
		end)
	end
	if cached == nil or cached == false then
		return nil
	end
	return cached
end

--- Whether one of `cwds` lives in `worktree_path`: that worktree already has a
--- session, so the sidebar draws the session row and no worktree row.
local function worktree_covered(worktree_path: string, cwds: { string }): boolean
	for _, cwd in cwds do
		if config.is_path_inside(cwd, worktree_path) then
			return true
		end
	end
	return false
end

-- Agent turns that ended while the user was in another session, one kv key per
-- agent pane: `unseen:<pane>` = "done" | "failed". omp-status's scheme: the
-- marks survive reloads, every window half shares them, and a write touches
-- one key, so two windows never clobber each other's marks. A pane this window
-- never sees close (a restart that reids panes) can leave a stale key behind;
-- it is inert.
local UNSEEN_PREFIX = "unseen:"

local function get_unseen(pane: number): ("done" | "failed")?
	local ok, value = pcall(function()
		return tern.kv.get(UNSEEN_PREFIX .. tostring(pane))
	end)
	if ok and (value == "done" or value == "failed") then
		return value
	end
	return nil
end

local function set_unseen(pane: number, result: string?): ()
	pcall(function()
		tern.kv.set(UNSEEN_PREFIX .. tostring(pane), result)
	end)
end


--- Retires the unseen-finish marks of the session the window is showing: the
--- user is looking at it, so its green and red dots stop being news. Runs on
--- every refresh cycle — sidebar open or not — so visiting a session always
--- counts.
local function sweep_unseen(cx: WindowCx): ()
	local ok, cur = pcall(function()
		return cx.sessions:current()
	end)
	if not ok or cur == nil then
		return
	end
	local ok_p, raw_panes = pcall(function()
		return cx.session:panes()
	end)
	if not ok_p or type(raw_panes) ~= "table" then
		return
	end
	local ok_t, raw_tabs = pcall(function()
		return cx.session:tabs()
	end)
	if not ok_t or type(raw_tabs) ~= "table" then
		return
	end
	local tab_session: { [number]: number } = {}
	for _, tab in raw_tabs do
		tab_session[tab.id] = tab.session
	end
	for _, pane in raw_panes do
		local tab = pane.tab
		if tab ~= nil and tab_session[tab] == cur.id and get_unseen(pane.pane) ~= nil then
			set_unseen(pane.pane, nil)
		end
	end
end

--- Every session as the sidebar draws it — its repository root, the states of
--- its agent tabs, and how their turns ended unseen (the status dot) — and,
--- per repository, the worktrees no session covers. A parked pane has no tab,
--- so a parked agent joins no session until it is dealt back into one. A cwd
--- that does not exist locally (a remote session's path) is never handed to git
--- and covers no worktree.
local function collect_sidebar(cx: WindowCx): (
	{ sidebar.SessionInput },
	{ [string]: { sidebar.WorktreeInput } }
)
	local ok_s, raw_sessions = pcall(function()
		return cx.session:sessions()
	end)
	local sessions: { SessionInfo } = if ok_s and type(raw_sessions) == "table" then raw_sessions else {}
	local ok_t, raw_tabs = pcall(function()
		return cx.session:tabs()
	end)
	local tabs: { TabInfo } = if ok_t and type(raw_tabs) == "table" then raw_tabs else {}
	local ok_p, raw_panes = pcall(function()
		return cx.session:panes()
	end)
	local panes: { PaneInfo } = if ok_p and type(raw_panes) == "table" then raw_panes else {}

	local tab_session: { [number]: number } = {}
	local tab_cwd: { [number]: string } = {}
	for _, tab in tabs do
		tab_session[tab.id] = tab.session
		if tab.cwd ~= nil and tab.cwd ~= "" then
			tab_cwd[tab.id] = tab.cwd
		end
	end

	local pane_session: { [number]: number } = {}
	local pane_cwd: { [number]: string } = {}
	for _, pane in panes do
		local tab = pane.tab
		if tab ~= nil then
			local session = tab_session[tab]
			if session ~= nil then
				pane_session[pane.pane] = session
				if pane.cwd ~= nil and pane.cwd ~= "" and pane_cwd[session] == nil then
					pane_cwd[session] = pane.cwd
				end
			end
		end
	end

	local agent_states: { [number]: { sidebar.AgentState } } = {}
	local ok_a, raw_agents = pcall(function()
		return cx.agents:list()
	end)
	if ok_a and type(raw_agents) == "table" then
		for _, agent in raw_agents do
			local session = pane_session[agent.pane]
			if session ~= nil then
				local states = agent_states[session]
				if states == nil then
					states = {}
					agent_states[session] = states
				end
				table.insert(states, agent.state)
			end
		end
	end

	-- Unseen turn finishes, merged per session with green over red: a pane
	-- whose turn ended "done" beats one whose ended "failed".
	local unseen_by_session: { [number]: ("done" | "failed") } = {}
	for _, pane in panes do
		if pane.kind == "agent" then
			local pane_session_id = pane_session[pane.pane]
			local result = if pane_session_id ~= nil then get_unseen(pane.pane) else nil
			if result ~= nil and unseen_by_session[pane_session_id] ~= "done" then
				unseen_by_session[pane_session_id] = result
			end
		end
	end

	local session_cwds: { [string]: { string } } = {}
	local out: { sidebar.SessionInput } = {}
	for _, session in sessions do
		local rep: string? = nil
		for _, tab_id in session.tabs do
			local cwd = tab_cwd[tab_id]
			if cwd ~= nil then
				rep = cwd
				break
			end
		end
		if rep == nil then
			rep = pane_cwd[session.id]
		end
		local repo_root: string? = nil
		if rep ~= nil and tern.fs.exists(rep) then
			repo_root = resolve_sidebar_repo(rep)
		end
		if repo_root ~= nil and rep ~= nil then
			local cwds = session_cwds[repo_root]
			if cwds == nil then
				cwds = {}
				session_cwds[repo_root] = cwds
			end
			table.insert(cwds, rep)
		end
		table.insert(out, {
			id = session.id,
			name = session.name,
			current = session.current,
			locked = session.locked,
			repo_root = repo_root,
			agents = agent_states[session.id] or {},
			unseen = unseen_by_session[session.id],
			workspace = store.find_by_session(session.id, session.name) ~= nil,
		})
	end

	-- Worktrees git has that no session of the group covers: a click opens
	-- their session instead of making a worktree. The row map carries the
	-- directory back to the click handler; a reloaded canvas can outrun the
	-- first list, so that handler also falls back to the record a key names.
	local worktree_groups: { [string]: { sidebar.WorktreeInput } } = {}
	sidebar_worktree_rows = {}
	for root, cwds in session_cwds do
		local worktrees = cached_worktrees(root)
		if worktrees ~= nil then
			local rows: { sidebar.WorktreeInput } = {}
			for _, worktree in worktrees do
				if not worktree.bare
					and not worktree.prunable
					and tern.fs.exists(worktree.path)
					and not worktree_covered(worktree.path, cwds)
				then
					local row: sidebar.WorktreeInput = {
						path = worktree.path,
						branch = worktree.branch,
					}
					table.insert(rows, row)
					sidebar_worktree_rows[sidebar.worktree_key(worktree.path)] = {
						repo_root = root,
						path = worktree.path,
						branch = worktree.branch,
					}
				end
			end
			if #rows > 0 then
				worktree_groups[root] = rows
			end
		end
	end
	return out, worktree_groups
end

-- Group order and folds live in the plugin's key/value store, so the order is
-- the same in every window and a fold survives reloads. A fold is one key per
-- repository — `fold:<root>` = true while folded — so two windows toggling
-- different groups never overwrite each other; the order is one list, written
-- whole whenever a group moves.
local GROUP_ORDER_KEY = "group_order"
local FOLD_PREFIX = "fold:"
local FOLD_UNKNOWN = FOLD_PREFIX .. "no-repository"

local function fold_key(root: string): string
	if root == "" then
		return FOLD_UNKNOWN
	end
	return FOLD_PREFIX .. root
end

local function group_folded(root: string): boolean
	local ok, value = pcall(function()
		return tern.kv.get(fold_key(root))
	end)
	return ok and value == true
end

local function stored_group_order(): { string }
	local ok, value = pcall(function()
		return tern.kv.get(GROUP_ORDER_KEY)
	end)
	if not ok or type(value) ~= "table" then
		return {}
	end
	local order: { string } = {}
	for _, root in value do
		if type(root) == "string" and root ~= "" then
			table.insert(order, root)
		end
	end
	return order
end

local function write_group_order(order: { string }): ()
	pcall(function()
		tern.kv.set(GROUP_ORDER_KEY, order)
	end)
end

--- The view state for one build: the stored order, and whether each group the
--- rows need is folded.
local function sidebar_state(
	sessions: { sidebar.SessionInput },
	worktrees: { [string]: { sidebar.WorktreeInput } }
): sidebar.SidebarState
	local folds: { [string]: boolean } = {}
	local seen: { [string]: boolean } = {}
	local function mark(root: string): ()
		if not seen[root] then
			seen[root] = true
			folds[root] = group_folded(root)
		end
	end
	for _, session in sessions do
		mark(if session.repo_root ~= nil then session.repo_root else "")
	end
	for root, rows in worktrees do
		if #rows > 0 then
			mark(root)
		end
	end
	return { order = stored_group_order(), folds = folds }
end

--- Builds the view and keeps the group list a fold or reorder action needs.
local function build_sidebar_view(
	sessions: { sidebar.SessionInput },
	worktrees: { [string]: { sidebar.WorktreeInput } }
): Node
	local view, groups = sidebar.build(sessions, worktrees, sidebar_state(sessions, worktrees))
	sidebar_groups = groups
	return view
end

--- The repository root a canvas action's node names, or nil when the node is
--- not one of the groups the last build drew.
local function action_group_root(node: string): string?
	local padded = "." .. node .. "."
	for _, group in sidebar_groups do
		-- A fold lands on the head (its own key); a swipe lands on the 6-dot
		-- handle (`grp-<key>`) that lifts.
		if string.find(padded, "." .. group.key .. ".", 1, true) ~= nil
			or string.find(padded, ".grp-" .. group.key .. ".", 1, true) ~= nil
		then
			return group.root
		end
	end
	return nil
end

--- Folds or unfolds one group, stored for every window and reload.
local function toggle_group(root: string, cx: WindowCx): ()
	local folded = group_folded(root)
	pcall(function()
		tern.kv.set(fold_key(root), if folded then nil else true)
	end)
	refresh_sidebar(cx)
end

--- Moves one group a place up or down in the drawn order and stores the result.
--- The canvas reports only where a dragged child landed, never which child
--- moved, so a reorder is a one-place move from the node the user swiped.
local function move_group(root: string, delta: number, cx: WindowCx): ()
	if root == "" then
		return
	end
	local order: { string } = {}
	for _, group in sidebar_groups do
		if group.root ~= "" then
			table.insert(order, group.root)
		end
	end
	local from = table.find(order, root)
	if from == nil then
		return
	end
	local to = from + delta
	if to < 1 or to > #order then
		return
	end
	order[from], order[to] = order[to], order[from]
	write_group_order(order)
	refresh_sidebar(cx)
end

--- The share of its parent split a pane takes: `ratio` as the first child,
--- `1 - ratio` as the second. A pane deeper in the tree reports its own split,
--- which is the share a re-open reproduces.
local function pane_share(node: TabTree, pane: number): number?
	local first = node[1]
	if first == nil then
		return nil
	end
	local ratio = if node.ratio ~= nil then node.ratio else 0.5
	if first.pane == pane then
		return ratio
	end
	local second = node[2]
	if second ~= nil and second.pane == pane then
		return 1 - ratio
	end
	local nested = pane_share(first, pane)
	if nested ~= nil then
		return nested
	end
	if second ~= nil then
		return pane_share(second, pane)
	end
	return nil
end

--- Reads the width the user left the sidebar at, so a re-open keeps it: the
--- share of a canvas in the tab the window shows (the one the user just
--- resized), else of any canvas this window feeds.
local function remember_sidebar_ratio(cx: WindowCx): ()
	local focused_tab: number? = nil
	local ok_f, focused = pcall(function()
		return cx.session:focused()
	end)
	if ok_f and focused ~= nil then
		local ok_ft, tab_of_focused = pcall(function()
			return cx.session:tab_of(focused)
		end)
		if ok_ft then
			focused_tab = tab_of_focused
		end
	end
	local share_current: number? = nil
	local share_any: number? = nil
	for pane in pairs(sidebar_panes) do
		local ok_t, tab = pcall(function()
			return cx.session:tab_of(pane)
		end)
		if ok_t and tab ~= nil then
			local ok_l, layout = pcall(function()
				return cx.session:layout(tab)
			end)
			if ok_l and layout ~= nil then
				local share = pane_share(layout.root, pane)
				if share ~= nil and share > 0 and share < 1 then
					share_any = share
					if tab == focused_tab then
						share_current = share
					end
				end
			end
		end
	end
	local best = if share_current ~= nil then share_current else share_any
	if best ~= nil then
		sidebar_ratio = best
	end
end

--- Rebuilds the sidebar view and feeds it to every canvas this window owns.
function refresh_sidebar(cx: WindowCx): ()
	local sessions, worktrees = collect_sidebar(cx)
	local view = build_sidebar_view(sessions, worktrees)
	local now = tern.now()
	for pane in pairs(sidebar_panes) do
		if now - (sidebar_opened_at[pane] or 0) < SIDEBAR_SETTLE_MS then
			continue
		end
		local ok, err = pcall(function()
			cx.canvas:set(pane, { view = view })
		end)
		if not ok then
			-- A canvas that stopped taking updates (its pane closed mid-render) is
			-- not something the user can act on; drop it and keep feeding the rest.
			sidebar_panes[pane] = nil
			sidebar_opened_at[pane] = nil
			sidebar_parked[pane] = nil
			tern.log.warn("workspace: sidebar update failed", pane, tostring(err))
		end
	end
	remember_sidebar_ratio(cx)
end

--- Opens the sidebar as a right split of the focused pane, at the width it last
--- had or a default, and adopts the new canvas pane. `announce` toasts a
--- failure; the follow-in only logs it and stops following.
local function open_sidebar(cx: WindowCx, announce: boolean): ()
	local sessions, worktrees = collect_sidebar(cx)
	local view = build_sidebar_view(sessions, worktrees)
	local ratio = sidebar_ratio
	if ratio == nil or ratio <= 0 or ratio >= 1 then
		ratio = SIDEBAR_DEFAULT_RATIO
	end
	local ok, pane, open_err = pcall(function()
		return cx.canvas:open({
			title = SIDEBAR_TITLE,
			view = view,
			about = SIDEBAR_ABOUT,
			dir = "right",
			ratio = ratio,
			focus = false,
		})
	end)
	if not ok or pane == nil then
		sidebar_follow = false
		local reason = if open_err ~= nil then tostring(open_err) else "canvas unavailable"
		if announce then
			cx:toast("error", "Could not open the sessions sidebar", reason)
		else
			tern.log.warn("workspace: sidebar open failed", reason)
		end
		return
	end
	sidebar_panes[pane] = true
	sidebar_opened_at[pane] = tern.now()
	sidebar_parked[pane] = false
	sidebar_follow = true
	-- The view `open` drew came from whatever the collect knew then, and the
	-- first refresh inside the settle window is skipped; one refresh after it
	-- lands the answers that arrived meanwhile (repository roots, agents).
	tern.timer(SIDEBAR_SETTLE_MS, function(cx1: WindowCx?)
		if cx1 ~= nil and next(sidebar_panes) ~= nil then
			refresh_sidebar(cx1)
		end
	end)
end

--- Closes every sidebar canvas this window feeds, remembering the width first.
local function close_sidebar(cx: WindowCx): ()
	remember_sidebar_ratio(cx)
	for pane in pairs(sidebar_panes) do
		local ok, err = pcall(function()
			cx.layout:close(pane)
		end)
		if not ok then
			tern.log.warn("workspace: sidebar close failed", pane, tostring(err))
		end
	end
	sidebar_panes = {}
	sidebar_opened_at = {}
	sidebar_parked = {}
	sidebar_follow = false
end

--- Deals a parked canvas back into the current tab, so the toggle shows the
--- sidebar the user set aside instead of closing it. False when none moved.
local function show_parked_sidebar(cx: WindowCx): boolean
	for pane in pairs(sidebar_panes) do
		if sidebar_parked[pane] then
			local ok, moved = pcall(function()
				return cx.layout:unpark(pane, { focus = false })
			end)
			if ok and moved then
				sidebar_parked[pane] = nil
				sidebar_follow = true
				refresh_sidebar(cx)
				return true
			end
		end
	end
	return false
end

--- Whether one of this window's canvases sits in `tab_id`.
local function sidebar_in_tab(cx: WindowCx, tab_id: number): boolean
	for pane in pairs(sidebar_panes) do
		local ok, tab = pcall(function()
			return cx.session:tab_of(pane)
		end)
		if ok and tab == tab_id then
			return true
		end
	end
	return false
end

--- Whether any canvas this window feeds is parked: the sidebar is set aside
--- in its session's deck, so following must not open another one. Parking is
--- the user's "off": a visible canvas in another tab does not revive it.
local function sidebar_any_parked(): boolean
	for pane in pairs(sidebar_panes) do
		if sidebar_parked[pane] then
			return true
		end
	end
	return false
end

--- Whether a fed canvas is in a tab rather than parked.
local function sidebar_any_visible(): boolean
	for pane in pairs(sidebar_panes) do
		if not sidebar_parked[pane] then
			return true
		end
	end
	return false
end

--- Keeps a sidebar in whatever tab the window shows: when none of the fed
--- canvases lives in the focused pane's tab, one opens there, so the sidebar
--- follows tab switches instead of hiding with the tab it opened in. A parked
--- canvas names no tab; while one is parked the whole window stops following,
--- because parking is how the user turns the sidebar off.
local function follow_sidebar(cx: WindowCx): ()
	if not sidebar_follow then
		return
	end
	if sidebar_any_parked() then
		return
	end
	local ok_f, focused = pcall(function()
		return cx.session:focused()
	end)
	if not ok_f or focused == nil then
		return
	end
	local ok_t, tab = pcall(function()
		return cx.session:tab_of(focused)
	end)
	if not ok_t or tab == nil then
		return
	end
	if not sidebar_in_tab(cx, tab) then
		open_sidebar(cx, false)
	end
end

--- Coalesces the burst of events a session switch or an agent turn makes into
--- one sidebar re-render, a frame later.
local function schedule_sidebar_refresh(): ()
	if sidebar_refresh_due then
		return
	end
	sidebar_refresh_due = true
	tern.timer(SIDEBAR_REFRESH_MS, function(cx: WindowCx?)
		sidebar_refresh_due = false
		if cx == nil then
			return
		end
		sweep_unseen(cx)
		discover_sidebar(cx)
		follow_sidebar(cx)
		if next(sidebar_panes) ~= nil then
			refresh_sidebar(cx)
		end
	end)
end

--- Merges canvases this plugin owns into the tracked set. Canvases persist
--- reloads and daemon restarts, but a fresh window's replicas can arrive after
--- `window_start`, so this runs on every refresh cycle, not only at startup.
function discover_sidebar(cx: WindowCx): ()
	local ok, canvases = pcall(function()
		return cx.canvas:list()
	end)
	if not ok or type(canvases) ~= "table" then
		tern.log.warn("workspace: canvas list failed", tostring(canvases))
		return
	end
	local found = false
	for _, canvas in canvases do
		if canvas.owner == tern.plugin.id then
			sidebar_panes[canvas.pane] = true
			found = true
		end
	end
	if found then
		sidebar_follow = true
	end
	-- A parked canvas is still listed, but its park state is the window's: only
	-- its pane read knows it, and the tab check would take it for closed.
	if found then
		local ok_p, panes = pcall(function()
			return cx.session:panes()
		end)
		if ok_p and type(panes) == "table" then
			for _, pane in panes do
				if sidebar_panes[pane.pane] ~= nil then
					sidebar_parked[pane.pane] = pane.parked == true
				end
			end
		end
	end
end

--- Feeds whatever the window starts with: adopted canvases above, and a first
--- render so a persisted canvas shows current state instead of its last frame.
local function adopt_sidebar(cx: WindowCx): ()
	discover_sidebar(cx)
	if next(sidebar_panes) ~= nil then
		refresh_sidebar(cx)
	end
end

-- Commands
tern.command({
	id = "create",
	title = "Create worktree",
	icon = "folder-plus",
	keys = { "ctrl+alt+shift+w" },
	run = function(cx)
		create_flow.start(cx, nil)
	end,
})

tern.command({
	id = "create_from_branch",
	title = "Create worktree from branch",
	icon = "branch",
	run = function(cx)
		create_flow.from_branch(cx)
	end,
})

tern.command({
	id = "delete",
	title = "Delete worktree",
	icon = "trash",
	available = function(_cx)
		return app_state.active() ~= nil or store.count() > 0
	end,
	run = function(cx)
		delete_flow.start(cx, nil)
	end,
})

tern.command({
	id = "switch",
	title = "Switch worktree",
	icon = "tree",
	available = function(_cx)
		return store.count() > 0
	end,
	run = function(cx)
		switch_flow.start(cx)
	end,
})

tern.command({
	id = "configure",
	title = "Configure worktree settings",
	icon = "sliders",
	run = function(cx)
		configure_flow.start(cx)
	end,
})

tern.command({
	id = "sidebar",
	title = "Toggle sessions sidebar",
	icon = "sidebar",
	run = function(cx)
		sync_current_session(cx)
		discover_sidebar(cx)
		if sidebar_any_visible() then
			close_sidebar(cx)
		elseif not show_parked_sidebar(cx) then
			open_sidebar(cx, true)
		end
	end,
})

-- Files pane header button
tern.files.button({
	id = "create",
	title = "Create worktree from project",
	icon = "folder-plus",
	run = function(files, cx)
		create_flow.start(cx, files.root)
	end,
})

-- Status bar segments (Plugin segments widget)
tern.chrome.status(function(pane)
	local ws = resolve_active_for_pane(pane)
	local segments: { StatusSegment } = {
		{
			text = "Workspace",
			icon = "folder-plus",
			tone = "accent",
			command = "plugin.workspace.create",
		},
	}
	if app_state.creating() ~= nil then
		table.insert(segments, {
			text = "Creating " .. clip(app_state.creating() or "", 32),
			icon = "branch",
			tone = "accent",
		})
	end
	if ws ~= nil then
		table.insert(segments, {
			text = ws.name,
			icon = "tree",
			tone = "muted",
			command = "plugin.workspace.switch",
		})
		table.insert(segments, {
			text = "Delete",
			icon = "trash",
			tone = "error",
			command = "plugin.workspace.delete",
		})
	end
	return segments
end)

-- Widget bar widget + hover card with per-workspace Open/Delete actions
tern.chrome.widget(WIDGET_ID, {
	name = "Workspaces",
	description = "Create, switch, and delete git worktree workspaces",
	icon = "tree",
	styles = { "text" },
	render = function(pane)
		local ws = resolve_active_for_pane(pane)
		local all = store.list()

		local card: { WidgetCardRow } = {
			{
				id = "_actions",
				label = "Workspaces",
				text = tostring(#all) .. (if #all == 1 then " workspace" else " workspaces"),
				actions = {
					{ id = "create", label = "+ New" },
					{ id = "configure", label = "Settings" },
				},
			},
		}

		local limit = math.min(#all, MAX_CARD_WORKSPACES)
		for i = 1, limit do
			local rec = all[i]
			local is_current = ws ~= nil and ws.id == rec.id
			local actions: { WidgetCardButton } = {}
			if not is_current then
				table.insert(actions, { id = "switch", label = "Open" })
			end
			table.insert(actions, { id = "delete", label = "Delete" })
			table.insert(card, {
				id = rec.id,
				label = clip(rec.repo_name, 48),
				text = clip(rec.branch .. (if is_current then " (current)" else ""), 180),
				tone = if is_current then "accent" else nil,
				actions = actions,
			})
		end

		local text: string
		if app_state.creating() ~= nil then
			text = "Creating " .. clip(app_state.creating() or "", 24) .. "…"
		elseif ws ~= nil then
			text = ws.name
		elseif #all > 0 then
			text = "Workspaces (" .. tostring(#all) .. ")"
		else
			text = "+ Workspace"
		end

		return {
			text = text,
			icon = if app_state.creating() ~= nil then "branch" elseif ws ~= nil then "tree" else "folder-plus",
			tone = if app_state.creating() ~= nil or ws ~= nil then "accent" else nil,
			title = "Click to create a workspace; hover to manage workspaces",
			command = "plugin.workspace.create",
			card = card,
		}
	end,
})

tern.on("widget_action", function(ev: WidgetActionEvent, cx: WindowCx)
	if ev.widget ~= WIDGET_ID then
		return false
	end
	if ev.act == "create" then
		create_flow.start(cx, nil)
		return true
	elseif ev.act == "configure" then
		configure_flow.start(cx)
		return true
	elseif ev.act == "switch" then
		local rec = store.get(ev.row)
		if rec ~= nil then
			switch_flow.open(cx, rec)
		end
		return true
	elseif ev.act == "delete" then
		delete_flow.start(cx, ev.row)
		return true
	end
	return false
end)

-- Sidebar actions: a group head's key names the group a fold applies to, the
-- 6-dot handle's key the group a swipe moves, a session row's key names the
-- session to switch to, and a worktree row's key names a worktree to open a
-- session in. The event carries its canvas's owner, so an action is handled
-- even before a refresh cycle has re-adopted the canvases after a reload or
-- restart.
tern.on("canvas_action", function(ev: CanvasAction, cx: WindowCx): boolean
	if ev.owner ~= tern.plugin.id then
		return false
	end
	if ev.act == "fold" or ev.act == "order-up" or ev.act == "order-down" then
		if not sidebar_panes[ev.pane] then
			sidebar_panes[ev.pane] = true
			sidebar_follow = true
		end
		local root = action_group_root(ev.node)
		if root == nil then
			return true
		end
		if ev.act == "fold" then
			toggle_group(root, cx)
		else
			move_group(root, if ev.act == "order-up" then -1 else 1, cx)
		end
		return true
	end
	if ev.act == "open-worktree" then
		if not sidebar_panes[ev.pane] then
			sidebar_panes[ev.pane] = true
			sidebar_follow = true
		end
		local id = string.match(ev.node, "wt%-(%w+)")
		local key = if id ~= nil then "wt-" .. id else nil
		local row = if key ~= nil then sidebar_worktree_rows[key] else nil
		if row == nil and id ~= nil then
			-- A canvas that outlived a reload can be clicked before its first
			-- worktree list lands; a worktree this plugin recorded still answers.
			local rec = store.get(id)
			if rec ~= nil then
				row = { repo_root = rec.repo_root, path = rec.path, branch = rec.branch }
			end
		end
		if row == nil then
			tern.log.warn("workspace: sidebar click matched no worktree", ev.node)
			return true
		end
		attach_flow.open(cx, row.repo_root, row.path, row.branch)
		sync_current_session(cx)
		discover_sidebar(cx)
		follow_sidebar(cx)
		if next(sidebar_panes) ~= nil then
			refresh_sidebar(cx)
		end
		return true
	end
	if ev.act ~= "switch" then
		return false
	end
	if not sidebar_panes[ev.pane] then
		sidebar_panes[ev.pane] = true
		sidebar_follow = true
	end
	local session_id = tonumber(string.match(ev.node, "sess%-(%d+)"))
	local ok, raw_sessions = pcall(function()
		return cx.session:sessions()
	end)
	local target: SessionInfo? = nil
	if ok and type(raw_sessions) == "table" then
		for _, session in raw_sessions do
			if (session_id ~= nil and session.id == session_id)
				or (session_id == nil and session.name == ev.text)
			then
				target = session
				break
			end
		end
	end
	if target == nil then
		-- Our row, gone between renders: consume the click rather than toasting
		-- that nothing handles it.
		tern.log.warn("workspace: sidebar click matched no session", ev.node, tostring(ev.text))
		return true
	end
	local ok_switch, switch_err = pcall(function()
		cx.sessions:switch(target.id)
	end)
	if not ok_switch then
		cx:toast("error", "Could not switch session", tostring(switch_err))
		return true
	end
	sync_current_session(cx)
	discover_sidebar(cx)
	follow_sidebar(cx)
	if next(sidebar_panes) ~= nil then
		refresh_sidebar(cx)
	end
	return true
end)

-- Session lifecycle listeners
tern.on("window_start", function(cx: WindowCx)
	store.reload()
	sync_current_session(cx)
	adopt_sidebar(cx)
	tern.chrome.refresh()
end)

tern.on("focus", function(_ev: FocusEvent, cx: WindowCx)
	sync_current_session(cx)
	schedule_sidebar_refresh()
end)

tern.on("tab_created", function(_ev: any, cx: WindowCx)
	sync_current_session(cx)
	schedule_sidebar_refresh()
end)

tern.on("tab_closed", function(_ev: any, cx: WindowCx)
	sync_current_session(cx)
	schedule_sidebar_refresh()
end)

tern.on("pane_created", function(_ev: any, cx: WindowCx)
	sync_current_session(cx)
	schedule_sidebar_refresh()
end)

tern.on("pane_closed", function(ev: PaneEvent, cx: WindowCx)
	set_unseen(ev.pane, nil)
	if sidebar_panes[ev.pane] ~= nil then
		sidebar_panes[ev.pane] = nil
		sidebar_opened_at[ev.pane] = nil
		sidebar_parked[ev.pane] = nil
		-- The last canvas going means the sidebar is closed, not that it should
		-- re-open in the next session the window shows.
		if next(sidebar_panes) == nil then
			sidebar_follow = false
		end
	end
	sync_current_session(cx)
	schedule_sidebar_refresh()
end)

tern.on("cwd", function(_ev: CwdEvent, cx: WindowCx)
	sync_current_session(cx)
	schedule_sidebar_refresh()
end)

tern.on("session_ended", function(ev: SessionEndedEvent, cx: WindowCx)
	store.clear_session(ev.session)
	sync_current_session(cx)
	tern.chrome.refresh()
	schedule_sidebar_refresh()
end)

-- Agent tab state: the sidebar's status dot. A new turn makes the next finish
-- news again.
tern.on("agent_state", function(ev: AgentStateEvent, _cx: WindowCx)
	if ev.new == "working" and get_unseen(ev.pane) ~= nil then
		set_unseen(ev.pane, nil)
	end
	schedule_sidebar_refresh()
end)

-- An agent turn that ended while the window showed another session is news:
-- the sidebar's green (done) or red (failed) dot, until the user visits the
-- session or the agent's next turn starts. Exited and closed agents carry no
-- result to show. omp-status's rule, at session grain.
tern.on("agent_finished", function(ev: AgentFinishedEvent, cx: WindowCx)
	if ev.result == "done" or ev.result == "failed" then
		local session = session_ops.of_pane(cx, ev.pane)
		local ok, cur = pcall(function()
			return cx.sessions:current()
		end)
		if session ~= nil and (not ok or cur == nil or cur.id ~= session) then
			if get_unseen(ev.pane) ~= ev.result then
				set_unseen(ev.pane, ev.result)
			end
		else
			set_unseen(ev.pane, nil)
		end
	else
		set_unseen(ev.pane, nil)
	end
	schedule_sidebar_refresh()
end)
