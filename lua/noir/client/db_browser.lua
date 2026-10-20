local DBBrowser = Noir.DBBrowser or {}
Noir.DBBrowser = DBBrowser

-- A tree of tables -> columns for a chosen realm, hosted like the Entity Search: as
-- the "database" sidebar view, and via right-click as a standalone DFrame.
local PANEL = {}

function PANEL:Init()
	self.Realm = "self"

	local combo = vgui.Create("DComboBox", self)
	combo:Dock(TOP)
	combo:DockMargin(4, 4, 4, 0)
	combo:SetSkin("Noir")
	combo:SetSortItems(false)
	combo.OnSelect = function(_, _, _, data)
		self.Realm = data
		self:Refresh()
	end

	self.RealmCombo = combo

	-- The same action as a double-click, spelled out: the tree is also hosted in a
	-- bare window where there's no sidebar action bar to reach for.
	local load = vgui.Create("DButton", self)
	load:Dock(BOTTOM)
	load:DockMargin(4, 2, 4, 4)
	load:SetTall(22)
	load:SetSkin("Noir")
	load:SetText("Load table")
	load:SetIcon("icon16/table_go.png")
	load:SetEnabled(false)
	load.DoClick = function() self:ActivateNode(self.SelectedNode) end
	self.LoadButton = load

	self:PopulateRealms()
	-- The tree belongs to Populate(); creating one here too leaves an orphan behind it.
	self:Refresh()
end

-- Runs a node's table into a SQL tab. Nodes that stand for a relation carry their own
-- Query, so following one lands on the related rows rather than the whole table.
function PANEL:ActivateNode(node)
	if not node or not node.TableName then return end
	local query = node.Query or Format("SELECT * FROM %s LIMIT 50", Noir.DB.Ident(node.TableName))
	Noir.Editor.Database.OpenQueryTab(self:GetRealm(), query, true)
end

function PANEL:SetSelectedNode(node)
	self.SelectedNode = (node and node.TableName) and node or nil
	if IsValid(self.LoadButton) then
		self.LoadButton:SetEnabled(self.SelectedNode ~= nil)
		self.LoadButton:SetText(self.SelectedNode and ("Load " .. self.SelectedNode.TableName) or "Load table")
	end
end

-- The shown value is set directly rather than via AddChoice's select flag, so this
-- doesn't fire OnSelect and re-enter Refresh mid-build.
function PANEL:PopulateRealms()
	local combo = self.RealmCombo
	combo:Clear()
	combo:AddChoice("Local", "self")
	combo:AddChoice("Server", "server")
	for _, ply in ipairs(player.GetHumans()) do
		combo:AddChoice(ply:Nick(), ply)
	end

	if self.Realm == "self" then
		combo:SetValue("Local")
	elseif self.Realm == "server" then
		combo:SetValue("Server")
	elseif IsValid(self.Realm) and self.Realm:IsPlayer() then
		combo:SetValue(self.Realm:Nick())
	end
end

function PANEL:GetRealm()
	return self.Realm or "self"
end

function PANEL:Refresh()
	if self.PendingSchema then
		Noir.Network.CancelRequest(self.PendingSchema)
		self.PendingSchema = nil
	end

	-- A DB query has no fallback runtime, so name the reason in the tree rather than
	-- render an empty schema.
	if self:GetRealm() ~= "self" and not Noir.Network.IsAvailable() then
		self:Populate(nil, "(" .. Noir.Network.NoRemoteError .. ")")
		return
	end

	self.PendingSchema = Noir.DB.SendSchema(self:GetRealm(), function(schema)
		self.PendingSchema = nil
		if IsValid(self) then self:Populate(schema) end
	end)
end

-- DTree has no reliable clear, so the whole tree is recreated each refresh.
function PANEL:Populate(schema, emptyNote)
	if IsValid(self.Tree) then self.Tree:Remove() end
	local tree = vgui.Create("DTree", self)
	tree:Dock(FILL)
	tree:DockMargin(4, 4, 4, 4)
	tree:SetSkin("Noir")
	self.Tree = tree
	self.Schema = schema

	local tables = (schema or {}).tables or {}
	if #tables == 0 then
		tree:AddNode(emptyNote or "(no tables)", "icon16/database.png")
		return
	end

	for _, tbl in ipairs(tables) do
		local node = tree:AddNode(tbl.name, "icon16/database_table.png")
		node.TableName = tbl.name
		node:SetDoubleClickToOpen(false)
		for _, col in ipairs(tbl.columns or {}) do
			self:AddColumnNode(node, tbl, col)
		end

		self:AddRelationNodes(node, tbl)
	end

	self:SetSelectedNode(nil)

	-- DTree has no DoDoubleClick at all: DTree_Node wires both Label.DoClick and
	-- Label.DoDoubleClick to InternalDoClick, which only ever dispatches DoClick to the
	-- root. So the second click is detected here, on the same 0.3s window the node's own
	-- expand-on-double-click uses, and consumed (returning true) so the node doesn't
	-- also toggle. Nodes are switched to expand on a single click to make up for it.
	tree.DoClick = function(_, node)
		self:SetSelectedNode(node)
		if not node or not node.TableName then return false end
		if self.LastClickNode == node and SysTime() - (self.LastClickTime or 0) < 0.3 then
			self.LastClickNode, self.LastClickTime = nil, nil
			self:ActivateNode(node)
			return true
		end

		self.LastClickNode, self.LastClickTime = node, SysTime()
		return false
	end

	-- Dispatched at the root like DoClick, with `node` being the clicked node.
	tree.DoRightClick = function(_, node)
		if not node or not node.TableName then return end
		self:SetSelectedNode(node)
		self:OpenNodeMenu(node)
	end
end

-- A foreign key column reads as the relation it is: linked icon, the target spelled
-- out, and double-click following through to the referenced table.
function PANEL:AddColumnNode(parent, tbl, col)
	local DB = Noir.DB
	local pk = (tonumber(col.pk) or 0) > 0
	local fk = DB.FindForeignKey(tbl, col.name)
	local label = col.name .. (col.type and (" : " .. col.type) or "")
	local icon = pk and "icon16/key.png" or "icon16/bullet_black.png"
	if fk then icon = "icon16/link.png" end

	local to = fk and DB.ResolveFKTarget(self.Schema, fk)
	if fk then label = label .. "  →  " .. fk.table .. "." .. to end
	local node = parent:AddNode(label, icon)

	local hint = {tbl.name .. "." .. col.name}
	if col.notnull then hint[#hint + 1] = "NOT NULL" end
	if col.default then hint[#hint + 1] = "DEFAULT " .. tostring(col.default) end
	if pk then hint[#hint + 1] = "PRIMARY KEY" end
	if fk then
		local rel = "REFERENCES " .. fk.table .. "(" .. to .. ")"
		if fk.onUpdate then rel = rel .. " ON UPDATE " .. fk.onUpdate end
		if fk.onDelete then rel = rel .. " ON DELETE " .. fk.onDelete end
		hint[#hint + 1] = rel
		node.TableName = fk.table
		node.Query = Format("SELECT * FROM %s LIMIT 50", DB.Ident(fk.table))
	end

	node:SetTooltip(table.concat(hint, "\n"))
	return node
end

-- Both directions in one branch, so a table shows what it points at and what points
-- back at it without the user reading every other table.
function PANEL:AddRelationNodes(parent, tbl)
	local DB = Noir.DB
	local fks, refs = tbl.fks or {}, tbl.refs or {}
	if #fks == 0 and #refs == 0 then return end
	local branch = parent:AddNode("Relations", "icon16/arrow_switch.png")
	branch:SetDoubleClickToOpen(false)

	for _, fk in ipairs(fks) do
		local to = DB.ResolveFKTarget(self.Schema, fk)
		local node = branch:AddNode(Format("%s  →  %s.%s", fk.from, fk.table, to), "icon16/arrow_right.png")
		node:SetTooltip(Format("%s.%s references %s.%s", tbl.name, fk.from, fk.table, to))
		node.TableName = fk.table
		node.Query = Format("SELECT * FROM %s LIMIT 50", DB.Ident(fk.table))
	end

	for _, ref in ipairs(refs) do
		local node = branch:AddNode(Format("%s.%s  →  %s", ref.table, ref.from, ref.to or "rowid"), "icon16/arrow_left.png")
		node:SetTooltip(Format("%s.%s references %s.%s", ref.table, ref.from, tbl.name, ref.to or "rowid"))
		node.TableName = ref.table
		node.Query = Format("SELECT * FROM %s LIMIT 50", DB.Ident(ref.table))
	end
end

-- `false` means no LIMIT clause at all.
local SELECT_LIMITS = {10, 25, 50, 100, 500, 1000, false}

function PANEL:OpenNodeMenu(node)
	local tableName = node.TableName
	local menu = DermaMenu()
	menu:SetSkin("Noir")

	local submenu, option = menu:AddSubMenu("Select from " .. tableName)
	option:SetIcon("icon16/database_go.png")
	option:SetTextColor(Color(200, 200, 200))
	submenu:SetSkin("Noir")
	for _, limit in ipairs(SELECT_LIMITS) do
		local label = limit and ("LIMIT " .. limit) or "All rows"
		local ident = Noir.DB.Ident(tableName)
		local query = limit and Format("SELECT * FROM %s LIMIT %d", ident, limit) or Format("SELECT * FROM %s", ident)
		Noir.Utils.AddMenuOption(submenu, label, function()
			Noir.Editor.Database.OpenQueryTab(self:GetRealm(), query, true)
		end, "icon16/table.png")
	end

	Noir.Utils.AddMenuOption(menu, "Copy name", function() SetClipboardText(tableName) end, "icon16/page_copy.png")
	menu:Open()
end

vgui.Register("NoirDBTree", PANEL, "DPanel")

function DBBrowser.Open()
	if IsValid(DBBrowser.Frame) then DBBrowser.Frame:Remove() end
	local frame = Noir.Utils.CreateNoirWindow("Database Browser", 360, 520)

	local content = vgui.Create("NoirDBTree", frame)
	content:Dock(FILL)
	content:DockMargin(4, 26, 4, 4)
	frame.Content = content

	frame.OnRemove = function() DBBrowser.Frame = nil end
	DBBrowser.Frame = frame
	return frame
end

if Noir.Editor and Noir.Editor.Sidebar then
	Noir.Editor.Sidebar.RegisterView("database", {
		title = "Database",
		icon = "icon16/database.png",
		tooltip = "Database Browser",
		popout = function() DBBrowser.Open() end,
		actions = {
			{
				icon = "icon16/arrow_refresh.png",
				tooltip = "Refresh",
				onClick = function()
					local def = Noir.Editor.Sidebar.Views["database"]
					if def and IsValid(def.panel) then def.panel:Refresh() end
				end
			},
			{
				icon = "icon16/database_add.png",
				tooltip = "New SQL tab on this realm",
				onClick = function()
					local def = Noir.Editor.Sidebar.Views["database"]
					local realm = (def and IsValid(def.panel)) and def.panel:GetRealm() or "self"
					Noir.Editor.Database.NewTab(realm)
				end
			}
		},
		build = function(container)
			local panel = vgui.Create("NoirDBTree", container)
			return panel
		end
	})
end

return DBBrowser
