local FileTree = Noir.FileTree or {}
Noir.FileTree = FileTree

-- Lazy replacement for DTree_Node's built-in folder population. The built-in is
-- unusable on big trees for two reasons: FilePopulate builds every child panel in a
-- single frame, and expanding an already-populated node then kicks off a
-- PopulateChildren timer storm that file.Finds every grandchild. Here a folder is
-- read only when it is actually expanded, and its child nodes are created a few at a
-- time off a shared frame budget.
--
-- Listings go through Noir.FileBrowse, so a tree can just as well be rooted on the
-- server's filesystem; the only difference is that its listing arrives a round trip
-- later, which the job queue already tolerates.
FileTree.FrameBudget = 0.004
-- Always make this much progress per frame even if the budget is already blown, so a
-- heavy frame can't stall the queue entirely.
FileTree.MinPerFrame = 16
FileTree.Jobs = FileTree.Jobs or {}
-- Lower priority than building nodes: proving a folder empty only costs it its
-- expander, so it runs on whatever budget the populate queue leaves behind.
FileTree.Probes = FileTree.Probes or {}
-- Search paths that proved too expensive to probe, so their folders keep the
-- optimistic expander instead of stuttering the frame. Learned, not hardcoded.
FileTree.SkipProbe = FileTree.SkipProbe or {}
FileTree.ProbeAbortCost = 0.002
local FOLDER_ICON = "icon16/folder.png"
local LOADING_ICON = "icon16/hourglass.png"
local ERROR_ICON = "icon16/folder_delete.png"
local FILE_ICON = "icon16/page_white.png"
-- DTree_Node's own SetExpanded, which lazy nodes wrap to report the change. Looked up
-- off the registered control rather than an instance, and only on first use: on a
-- listen server this module can be included before derma registers its controls.
local baseSetExpanded
local function sortNames(list)
	table.sort(list, function(a, b) return string.lower(a) < string.lower(b) end)
	return list
end

-- Marks `node` as a lazily populated folder: it shows an expander but holds no child
-- nodes until FileTree.Populate runs, either explicitly or via the expander.
function FileTree.MakeFolder(node, folder, pathID, showFiles, wildcard, realm)
	node:SetFolder(folder or "")
	node:SetPathID(pathID)
	node:SetWildCard(wildcard or "*")
	node:SetShowFiles(showFiles ~= false)
	node:SetFileName(nil)
	-- Left false so the base FilePopulate stays a no-op and can never populate behind
	-- our back -- everything goes through FileTree.Populate.
	node:SetNeedsPopulating(false)
	node:SetIcon(FOLDER_ICON)
	node:CreateChildNodes()
	-- Whether a folder has children is itself a listing, which is the cost we're
	-- avoiding, so a folder claims to be expandable until the emptiness probe (or its
	-- own population) says otherwise.
	node:SetForceShowExpander(true)
	node.NoirLazy = true
	node.NoirRealm = realm or "self"
	node.NoirPopulated = false
	node.PopulateChildrenAndSelf = FileTree.NodePopulate
	node.SetExpanded = FileTree.NodeSetExpanded
	return node
end

-- DTree_Node:SetExpanded calls this and returns early when it returns true, which is
-- exactly the "children aren't built yet" case. Once populated we hand control back
-- to the base expand so it animates normally.
function FileTree.NodePopulate(node)
	if node.NoirPopulated then return false end
	FileTree.Populate(node)
	return true
end

-- Wraps the base expand purely to report the change, so a caller can persist which
-- folders are open. Only fires on an actual state change -- population finishing
-- re-asserts the current state and would otherwise report a second time.
function FileTree.NodeSetExpanded(node, expand, suppressAnimation)
	local was = node:GetExpanded()
	baseSetExpanded = baseSetExpanded or vgui.GetControlTable("DTree_Node").SetExpanded
	baseSetExpanded(node, expand, suppressAnimation)
	expand = expand and true or false
	if was == expand then return end
	local tree = node:GetRoot()
	if IsValid(tree) and tree.OnFolderExpanded then tree.OnFolderExpanded(node, expand) end
end

-- Lowercased compare: GMod normalises paths to lowercase on most search paths, but a
-- session's stored name can carry the caller's original casing.
function FileTree.FindChild(node, name)
	if not IsValid(node) or not IsValid(node.ChildNodes) or not name then return nil end
	local wanted = string.lower(name)
	for _, child in ipairs(node.ChildNodes:GetChildren()) do
		if child.GetText and string.lower(child:GetText() or "") == wanted then return child end
	end
	return nil
end

-- An empty folder is a leaf as far as the user is concerned, so drop its expander and
-- mark it populated -- there is nothing left to fetch if it is clicked.
local function markEmpty(node)
	if not IsValid(node) then return end
	node.NoirPopulated = true
	node:SetForceShowExpander(false)
	node:InvalidateLayout(true)
end

local function finishJob(job)
	local node = job.node
	node.NoirJob = nil
	node.NoirPopulated = true
	node:SetIcon(job.error and ERROR_ICON or FOLDER_ICON)
	if job.error then node.Label:SetTooltip(job.error) end
	-- Proven empty, so stop advertising an expander.
	if #job.folders == 0 and #job.files == 0 then node:SetForceShowExpander(false) end
	if node:GetExpanded() then
		-- Settles this node's height and propagates the invalidation up the chain.
		node:SetExpanded(true, true)
	else
		if IsValid(node.ChildNodes) then node.ChildNodes:SetVisible(false) end
		node:InvalidateLayout(true)
	end

	for _, callback in ipairs(job.callbacks) do
		callback(node)
	end
end

local function stepJob(job, deadline)
	local node = job.node
	local folderCount = #job.folders
	local total = folderCount + #job.files
	local added = 0
	while job.index <= total do
		if added >= FileTree.MinPerFrame and SysTime() >= deadline then return false end
		local i = job.index
		if i <= folderCount then
			local name = job.folders[i]
			local child = node:AddNode(name, FOLDER_ICON)
			FileTree.MakeFolder(child, string.Trim(job.folder .. "/" .. name, "/"), job.pathID, job.showFiles, job.wildcard, job.realm)
			-- The responder answers emptiness for as many children as it had time for;
			-- the rest are queued for the local probe, which only runs on leftover budget.
			local known = job.empty and job.empty[name]
			if known == true then
				markEmpty(child)
			elseif known == nil and not FileTree.IsRemote(job.realm) and not FileTree.SkipProbe[job.pathID] then
				table.insert(FileTree.Probes, child)
			end
		else
			local name = job.files[i - folderCount]
			local child = node:AddNode(name, FILE_ICON)
			child:SetFileName(string.Trim(job.folder .. "/" .. name, "/"))
		end

		job.index = i + 1
		added = added + 1
	end

	return true
end

function FileTree.IsRemote(realm)
	return Noir.FileBrowse.IsRemote(realm)
end

-- Builds `node`'s children if they aren't there yet, then calls `onDone(node)` -- at
-- once when the node is already populated, otherwise once the queued build finishes.
-- `onDone` never fires if the node is destroyed mid-build.
function FileTree.Populate(node, onDone)
	if not IsValid(node) or not node.NoirLazy then return end
	if node.NoirPopulated then
		if onDone then onDone(node) end
		return
	end

	if node.NoirJob then
		if onDone then table.insert(node.NoirJob.callbacks, onDone) end
		return node.NoirJob
	end

	local job = {
		node = node,
		folder = node:GetFolder() or "",
		pathID = node:GetPathID(),
		wildcard = node:GetWildCard() or "*",
		showFiles = node:GetShowFiles(),
		realm = node.NoirRealm or "self",
		folders = {},
		files = {},
		index = 1,
		-- A remote listing is a round trip away; the queue skips the job until it lands.
		pending = true,
		callbacks = onDone and {onDone} or {}
	}

	node.NoirJob = job
	node:SetIcon(LOADING_ICON)
	table.insert(FileTree.Jobs, job)
	Noir.FileBrowse.List(job.realm, job.pathID, job.folder, job.wildcard, job.showFiles, function(result)
		job.pending = false
		if not result.ok then
			job.error = result.error or "listing failed"
			return
		end

		job.folders = sortNames(result.folders or {})
		job.files = job.showFiles and sortNames(result.files or {}) or {}
		job.empty = result.empty
		-- Held for TakeListing: the file browser shows the same folder in its list pane
		-- and would otherwise pay for the identical listing twice.
		node.NoirListing = result
	end)

	return job
end

-- Hands over a node's listing exactly once, so a later refresh goes back to the
-- filesystem instead of serving a stale copy.
function FileTree.TakeListing(node, folder, realm)
	if not IsValid(node) or not node.NoirListing then return nil end
	if (node:GetFolder() or "") ~= (folder or "") then return nil end
	if (node.NoirRealm or "self") ~= (realm or "self") then return nil end
	local listing = node.NoirListing
	node.NoirListing = nil
	return listing
end

-- Replaces whatever `tree` held with a single root node, expanded and populating.
-- opts: pathID, folder, label, realm, showFiles (default true), wildcard, onReady.
function FileTree.SetRoot(tree, opts)
	tree:Clear()
	local root = tree:AddNode(opts.label or opts.pathID, FOLDER_ICON)
	FileTree.MakeFolder(root, opts.folder or "", opts.pathID, opts.showFiles ~= false, opts.wildcard, opts.realm)
	root:SetExpanded(true, true)
	FileTree.Populate(root, opts.onReady)
	return root
end

-- Walks `folder` (a "/"-joined path relative to `root`) one level at a time,
-- populating and expanding as it goes, then calls `onDone(node, partial)` with the
-- deepest node reached. `partial` is true when a path segment didn't exist.
function FileTree.Expand(root, folder, onDone)
	local parts = {}
	for _, part in ipairs(string.Split(folder or "", "/")) do
		if part ~= "" then table.insert(parts, part) end
	end

	local function descend(node, depth)
		if not IsValid(node) then return end
		if depth > #parts then
			if onDone then onDone(node, false) end
			return
		end

		local child = FileTree.FindChild(node, parts[depth])
		if not IsValid(child) then
			if onDone then onDone(node, true) end
			return
		end

		child:SetExpanded(true, true)
		FileTree.Populate(child, function(populated) descend(populated, depth + 1) end)
	end

	FileTree.Populate(root, function(node) descend(node, 1) end)
end

local function runProbes(deadline)
	local probes = FileTree.Probes
	while #probes > 0 and SysTime() < deadline do
		local node = table.remove(probes, 1)
		-- Expanded or already building in the meantime: its own listing is the answer.
		local stale = not IsValid(node) or node.NoirPopulated or node.NoirJob ~= nil
		local pathID = not stale and node:GetPathID() or nil
		if pathID and not FileTree.SkipProbe[pathID] then
			local started = SysTime()
			if Noir.FileBrowse.IsEmptyFolder(pathID, node:GetFolder() or "", node:GetShowFiles()) then
				markEmpty(node)
			end

			-- Learn that this search path is too expensive to tidy up: on GAME every
			-- probe outruns the frame budget, so the remaining folders keep their
			-- expander rather than costing a stutter each.
			if SysTime() - started > FileTree.ProbeAbortCost then FileTree.SkipProbe[pathID] = true end
		end
	end
end

hook.Add("Think", "NoirFileTreePopulate", function()
	local jobs = FileTree.Jobs
	if #jobs == 0 and #FileTree.Probes == 0 then return end
	local deadline = SysTime() + FileTree.FrameBudget
	-- Mostly FIFO and one job at a time: the tree the user is looking at finishes
	-- first rather than every pending folder crawling along together. Jobs still
	-- waiting on a remote listing are stepped over, not waited on.
	local i = 1
	while i <= #jobs and SysTime() < deadline do
		local job = jobs[i]
		if not IsValid(job.node) then
			table.remove(jobs, i)
		elseif job.pending then
			i = i + 1
		elseif stepJob(job, deadline) then
			table.remove(jobs, i)
			finishJob(job)
		else
			break
		end
	end

	runProbes(deadline)
end)
