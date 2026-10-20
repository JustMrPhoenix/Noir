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
	self:PopulateRealms()
	-- The tree belongs to Populate(); creating one here too leaves an orphan behind it.
	self:Refresh()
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

	local tables = (schema or {}).tables or {}
	if #tables == 0 then
		tree:AddNode(emptyNote or "(no tables)", "icon16/database.png")
		return
	end

	for _, tbl in ipairs(tables) do
		local node = tree:AddNode(tbl.name, "icon16/database_table.png")
		-- For the tree-level handler below: DTree dispatches double-clicks at the root,
		-- so a node-level DoDoubleClick never fires.
		node.TableName = tbl.name
		for _, col in ipairs(tbl.columns or {}) do
			local pk = (tonumber(col.pk) or 0) > 0
			local label = col.name .. (col.type and (" : " .. col.type) or "")
			node:AddNode(label, pk and "icon16/key.png" or "icon16/bullet_black.png")
		end
	end

	tree.DoDoubleClick = function(_, node)
		if not node or not node.TableName then return end
		Noir.Editor.Database.OpenQueryTab(self:GetRealm(), Format("SELECT * FROM %s LIMIT 50", node.TableName), true)
	end

	-- Dispatched at the root like DoDoubleClick, with `node` being the clicked node.
	tree.DoRightClick = function(_, node)
		if not node or not node.TableName then return end
		self:OpenNodeMenu(node)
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
		local query = limit and Format("SELECT * FROM %s LIMIT %d", tableName, limit) or Format("SELECT * FROM %s", tableName)
		Noir.Utils.AddMenuOption(submenu, label, function()
			Noir.Editor.Database.OpenQueryTab(self:GetRealm(), query, true)
		end, "icon16/table.png")
	end

	menu:Open()
end

function PANEL:OnRemove()
	if self.PendingSchema then Noir.Network.CancelRequest(self.PendingSchema) end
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
