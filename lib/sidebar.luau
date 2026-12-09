--!strict

-- The Sessions sidebar's view: one `tern.ui` tree built from every session, the
-- repository root each belongs to, the states of the agent blocks running in
-- them, and how their turns ended unseen. Pure — no cx, no processes, no disk —
-- so `window.luau` can call it from any handler, on the event budget, and feed
-- the tree to `cx.canvas`.
--
-- Shape: one group per repository, drawn as a `card` whose whole head is a
-- small action row, the sessions as one `list` of rows, and one right-aligned
-- status dot per row: green for a turn that finished while the user was in
-- another session, red when it failed, amber while an agent waits for input,
-- blue while one works — omp-status's colors, set by workspace.css over the
-- root's class. A repository with only one session draws no group head: just
-- its session row with the same drag handle and status dot. The head folds its
-- list on a click; a 6-dot handle left of the title (and left of a lone
-- session's row) moves the group on an up or down swipe, and it is the only
-- dragged area — Tern lifts the node that carries the swipe. Both arrive in
-- window.luau as canvas actions named by the head's or handle's key, because a
-- canvas fold is local and a canvas drag reports only the new index. The group
-- keys and repository roots come back as the second return value so the window
-- can persist the fold and the order. Rows are keyed `sess-<id>`, which is how
-- a canvas click names the row the user chose.

local config = require("./config")

local sidebar = {}

local ui = tern.ui

--- A state an agent block reports, as `cx.agents:list()` gives them.
export type AgentState = "idle" | "working" | "waiting_input" | "exited"

--- One session as the sidebar draws it.
export type SessionInput = {
	id: number,
	name: string,
	current: boolean,
	locked: boolean,
	--- Repository root the session belongs to, or nil while unresolved (or
	--- known not to be a repository).
	repo_root: string?,
	--- States of the agent blocks in the session's tabs, one entry per agent.
	agents: { AgentState },
	--- How an agent turn in this session ended while the user was in another
	--- session: "done" or "failed" (green or red). nil while there is no such
	--- turn to look at.
	unseen: ("done" | "failed")?,
	--- Whether the session belongs to a recorded workspace.
	workspace: boolean,
}

type Group = {
	key: string,
	label: string,
	root: string,
	untracked: boolean,
	sessions: { SessionInput },
}

--- What a build should remember from before: the user's group order (repository
--- roots, first shown first) and which groups they folded.
export type SidebarState = {
	order: { string }?,
	folds: { [string]: boolean }?,
}

--- One group as the build drew it, in draw order: its canvas key, and the
--- repository root it stands for ("" for the `No repository` group).
export type GroupInfo = {
	key: string,
	root: string,
}

--- Label of the group for sessions without a resolved repository; drawn last.
sidebar.UNKNOWN_LABEL = "No repository"

-- Drawn agent states, most demanding first. Idle and exited agents are not
-- news, so neither draws: a session whose agents are all idle or exited shows
-- no dot unless one of its turns ended unseen.
local STATE_ORDER: { AgentState } = { "waiting_input", "working" }
local STATE_TOKEN: { [AgentState]: string } = {
	working = "accent",
	waiting_input = "warning",
}

local UNSEEN_TOKEN: { [string]: string } = {
	done = "success",
	failed = "error",
}

--- The right-aligned status dot of one session, most demanding first: a turn
--- that ended unseen (window.luau merges "done" over "failed", green beats
--- red), then an agent waiting for input, then one working.
local function status_dot(session: SessionInput): { Span }
	local token: string? = nil
	if session.unseen ~= nil then
		token = UNSEEN_TOKEN[session.unseen]
	else
		for _, state in STATE_ORDER do
			if table.find(session.agents, state) ~= nil then
				token = STATE_TOKEN[state]
				break
			end
		end
	end
	if token == nil then
		return {}
	end
	return { ui.span("●", token) }
end

--- One session row. The current session is the bold one; a workspace session
--- wears the plugin's tree icon.
local function session_row(session: SessionInput): Item
	return {
		label = { ui.span(session.name, if session.current then "strong" else nil) },
		detail = if session.locked then "locked" else nil,
		value = status_dot(session),
		icon = if session.workspace or session.current then "tree" else nil,
		tone = if session.current then "accent" else nil,
	}
end

--- A group's sessions as one list. `ui.list` takes plain `Item` records, so the
--- click action and the row key — the parts a canvas click needs — are set on
--- the built children's `p`, the route the item element documents for the props
--- `Item` does not carry.
local function session_list(group: { SessionInput }): Node
	local items: { Item } = {}
	local current_key: string? = nil
	for _, session in group do
		table.insert(items, session_row(session))
		if session.current then
			current_key = "sess-" .. tostring(session.id)
		end
	end
	local list = ui.list(items)
	local children = list.c
	if children ~= nil then
		for index, child in children do
			local session = group[index]
			if session ~= nil then
				local props: { [string]: any } = if child.p ~= nil then child.p else {}
				props.key = "sess-" .. tostring(session.id)
				props.actions = { click = "switch" }
				child.p = props
			end
		end
	end
	local list_props: { [string]: any } = if list.p ~= nil then list.p else {}
	if current_key ~= nil then
		list_props.selected = current_key
	end
	list.p = list_props
	return list
end

--- The 6-dot handle that drags a group. Tern lifts the node carrying
--- `actions.swipe`, so only this handle moves the group; a side with nowhere to
--- go gets no swipe and the handle is inert. workspace.css keeps it invisible
--- until its row is hovered.
local function drag_handle(key: string, can_up: boolean, can_down: boolean): Node
	local swipe: { [string]: string } = {}
	if can_up then
		swipe.up = "order-up"
	end
	if can_down then
		swipe.down = "order-down"
	end
	local props: { [string]: any } = {
		class = "ws-drag",
		key = "grp-" .. key,
		aria = "Drag to reorder",
	}
	if next(swipe) ~= nil then
		props.actions = { swipe = swipe }
	end
	return ui.el("span", props, { ui.node("icon", { name = "grip" }) })
end

--- One group: a card with no built-in head whose body is the group's own head
--- row and, while open, its sessions. The head is the handle, the title and the
--- fold chevron; a click on it folds the group, and a swipe on the handle moves
--- it when there is somewhere to go, so the handle follows the pointer as the
--- drag preview. The head's key names the group a fold applies to and the
--- handle's key names it a move; the `No repository` group folds but never
--- moves, since it is always drawn last.
local function group_card(
	group: Group,
	open: boolean,
	can_up: boolean,
	can_down: boolean
): Node
	local head_props: { [string]: any } = {
		class = "ws-group-head",
		key = group.key,
		actions = { click = "fold" },
		attrs = {
			role = "button",
			["aria-expanded"] = if open then "true" else "false",
		},
	}
	local head = ui.el("div", head_props, {
		drag_handle(group.key, can_up, can_down),
		ui.el("span", { class = "ws-group-title" }, { ui.text({ ui.span(group.label) }) }),
		ui.el("span", { class = "ws-chevron" }, {
			ui.text({ ui.span(if open then "▾" else "▸", "muted") }),
		}),
	})
	local children: { Node } = { head }
	if open then
		table.insert(children, ui.el("div", { class = "ws-group-list" }, { session_list(group.sessions) }))
	end
	-- `ui.card` always writes a head (even an empty one) and its row would keep
	-- its height above the group row; a bare card node draws headerless, so its
	-- body padding is ours to set.
	return ui.node("card", { key = "card-" .. group.key }, children)
end

--- A repository with a single session needs no group head: its session row is
--- the group, with the same 6-dot handle before it for moving the repository.
local function single_row(group: Group, can_up: boolean, can_down: boolean): Node
	return ui.el("div", { class = "ws-single", key = "row-" .. group.key }, {
		drag_handle(group.key, can_up, can_down),
		session_list(group.sessions),
	})
end

--- A stable, sibling-unique node key from a path: `[^%w]` runs become `-`.
local function sanitize(path: string): string
	return (string.gsub(path, "[^%w]", "-"))
end

--- The view root: a column inside a `ws-sessions` div, the class workspace.css
--- scopes the dot colors to. A canvas draws its view root as a plain node, so
--- a `role` here never reaches the region element a block's root would tag.
local function view_root(children: { Node }): Node
	return ui.el("div", { class = "ws-sessions" }, { ui.col(children) })
end

--- The sidebar view: one group per repository, in the user's stored order with
--- groups it does not name yet after them by name, and sessions without a
--- repository last. A window without sessions shows a muted line instead. The
--- second return value carries each drawn group's key and root, in draw order.
function sidebar.build(
	sessions: { SessionInput },
	state: SidebarState?
): (Node, { GroupInfo })
	if #sessions == 0 then
		return view_root({ ui.text({ ui.span("No sessions yet", "muted") }) }), {}
	end

	-- Keys must be unique among the root's children and stable across renders
	-- (they keep a group's fold). `repo-unknown` is reserved for the group of
	-- sessions without a repository, and two roots that sanitize alike (`/a-b`
	-- and `/a/b`) get a numeric suffix, deterministically by first appearance.
	local used: { [string]: boolean } = { ["repo-unknown"] = true }
	local groups: { Group } = {}
	local by_root: { [string]: Group } = {}
	for _, session in sessions do
		local root = if session.repo_root ~= nil and session.repo_root ~= "" then session.repo_root else ""
		local group = by_root[root]
		if group == nil then
			local label = if root ~= "" then config.basename(root) else sidebar.UNKNOWN_LABEL
			if label == "" then
				label = root
			end
			local key = "repo-unknown"
			if root ~= "" then
				local base = "repo-" .. sanitize(root)
				key = base
				local n = 2
				while used[key] do
					key = base .. "-" .. tostring(n)
					n += 1
				end
				used[key] = true
			end
			group = {
				key = key,
				label = label,
				root = root,
				untracked = root == "",
				sessions = {},
			}
			by_root[root] = group
			table.insert(groups, group)
		end
		table.insert(group.sessions, session)
	end

	-- Drawn order: the stored roots first, in their stored order; roots the user
	-- has never moved come after them by name; the repository-less group is
	-- always last.
	local order: { string } = if state ~= nil and state.order ~= nil then state.order else {}
	local folds: { [string]: boolean } =
		if state ~= nil and state.folds ~= nil then state.folds else {}
	local rank: { [string]: number } = {}
	for index, root in order do
		if root ~= "" and rank[root] == nil then
			rank[root] = index
		end
	end
	table.sort(groups, function(a, b)
		if a.untracked ~= b.untracked then
			return b.untracked
		end
		local ra = rank[a.root]
		local rb = rank[b.root]
		if ra ~= nil or rb ~= nil then
			return (ra or math.huge) < (rb or math.huge)
		end
		return a.label:lower() < b.label:lower()
	end)

	local known_count = 0
	for _, group in groups do
		if not group.untracked then
			known_count += 1
		end
	end
	local children: { Node } = {}
	local infos: { GroupInfo } = {}
	local known_seen = 0
	for _, group in groups do
		local can_up = false
		local can_down = false
		if not group.untracked then
			known_seen += 1
			can_up = known_seen > 1
			can_down = known_seen < known_count
		end
		local node = if #group.sessions == 1
			then single_row(group, can_up, can_down)
			else group_card(group, folds[group.root] ~= true, can_up, can_down)
		table.insert(children, node)
		table.insert(infos, { key = group.key, root = group.root })
	end
	return view_root(children), infos
end

return sidebar
