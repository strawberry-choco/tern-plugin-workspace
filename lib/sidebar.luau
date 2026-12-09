--!strict

-- The Sessions sidebar's view: one `tern.ui` tree built from every session, the
-- repository root each belongs to, the states of the agent blocks running in
-- them, and how their turns ended unseen. Pure — no cx, no processes, no disk —
-- so `window.luau` can call it from any handler, on the event budget, and feed
-- the tree to `cx.canvas`.
--
-- Shape: one collapsible card per repository (the repo name as its head, the
-- session count as its meta), the sessions as one `list` of rows, and one
-- right-aligned status dot per row: green for a turn that finished while the
-- user was in another session, red when it failed, amber while an agent waits
-- for input, blue while one works — omp-status's colors, set by workspace.css
-- over the root's class. Rows are keyed `sess-<id>`, which is how a canvas click
-- names the row the user chose; cards are keyed by repo root, which is what
-- keeps a group's fold across re-renders.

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
	icon: string?,
	unknown: boolean,
	sessions: { SessionInput },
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

local function group_card(group: Group): Node
	local count = #group.sessions
	local props: CardProps = {
		icon = group.icon,
		meta = if count == 1 then "1 session" else string.format("%d sessions", count),
		key = group.key,
		collapsible = true,
	}
	return ui.card(group.label, { session_list(group.sessions) }, props)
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

--- The sidebar view: one card per repository, ordered by repo name, sessions
--- without one last. A window without sessions shows a muted line instead.
function sidebar.build(sessions: { SessionInput }): Node
	if #sessions == 0 then
		return view_root({ ui.text({ ui.span("No sessions yet", "muted") }) })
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
				icon = if root ~= "" then "folder" else nil,
				unknown = root == "",
				sessions = {},
			}
			by_root[root] = group
			table.insert(groups, group)
		end
		table.insert(group.sessions, session)
	end

	table.sort(groups, function(a, b)
		if a.unknown ~= b.unknown then
			return b.unknown
		end
		return a.label:lower() < b.label:lower()
	end)

	local children: { Node } = {}
	for _, group in groups do
		table.insert(children, group_card(group))
	end
	return view_root(children)
end

return sidebar
