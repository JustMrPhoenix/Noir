local Browser = Noir.FileBrowser or {}
Noir.FileBrowser = Browser
PANEL = {}
-- Folder listings are materialised a slice at a time off a frame budget rather than
-- in one blocking pass -- see Noir.FileTree for the matching treatment of the tree.
PANEL.QueueBudget = 0.003
-- Deliberately small: this floor ignores the budget, and a row costs ~0.3ms by the
-- time the list is a few hundred long, so a big floor is itself a stutter.
PANEL.QueueMinPerFrame = 4
-- DListView re-lays out every existing row whenever it is dirty, and AddLine dirties
-- it on every call -- an O(rows) pass per frame that grows to dominate the fill
-- (~1.5ms/frame at 600 rows). The fill suppresses it and lets it settle this often.
PANEL.ListLayoutInterval = 0.2
PANEL.AllowedExtensions = {
	["txt"] = true,
	["jpg"] = true,
	["png"] = true,
	["vtf"] = true,
	["dat"] = true,
	["json"] = true
}

local addColumn = Noir.Utils.AddListColumn

local function AddMenuOption(menu, label, callback, icon)
	local option = menu:AddOption(label, callback)
	option:SetIcon(icon)
	option:SetTextColor(Color(200, 200, 200))
	return option
end

local function recursiveDelete(name)
	local files, folders = file.Find(name .. "/*", "DATA")
	for _, v in pairs(files) do
		file.Delete(name .. "/" .. v)
	end

	for _, v in pairs(folders) do
		recursiveDelete(name .. "/" .. v)
	end

	file.Delete(name)
end

function PANEL:Init()
	self:SetSkin("Noir")
	self.Realm = "self"
	-- Header strip first, so the divider's FILL only ever sees what is left.
	local header = self:Add("DPanel")
	header:Dock(TOP)
	header:SetTall(22)
	header:SetBackgroundColor(Color(40, 40, 40))
	local realmCombo = Noir.Utils.MakeCombo(header, {
		{label = "Local", value = "self"},
		{label = "Server", value = "server"}
	}, "self")

	realmCombo:Dock(LEFT)
	realmCombo:DockMargin(2, 1, 4, 1)
	realmCombo:SetWide(90)
	realmCombo:SetTextColor(Color(200, 200, 200))
	realmCombo:SetTooltip("Browse this client's files, or the server's (needs Noir on the server, superadmin only)")
	realmCombo.OnSelect = function(_, _, _, value)
		realmCombo.NoirValue = value
		self:SetRealm(value)
	end

	self.RealmCombo = realmCombo
	local status = header:Add("DLabel")
	status:Dock(FILL)
	status:SetTextColor(Color(160, 160, 160))
	status:SetText("")
	self.StatusLabel = status
	self.Header = header
	local divider = self:Add("DHorizontalDivider")
	divider:Dock(FILL)
	divider:SetDividerWidth(4)
	divider:SetLeftMin(200)
	divider:SetLeftWidth(200)
	divider:SetRightMin(100)
	divider.m_DragBar.Paint = function(_, w, h)
		surface.SetDrawColor(30, 30, 30)
		surface.DrawRect(0, 0, w, h)
	end

	self.Divider = divider
	local tree = self:Add("DTree")
	tree:SetPaintBackground(false)
	tree.DoClick = function(_, node)
		local fileName = node.GetFileName and node:GetFileName()
		if fileName and fileName ~= "" then
			if self.SaveMode then
				self.FileNameEntry:SetText(string.GetFileFromFilename(fileName))
			elseif self.OnSelected then
				self:OnSelected(fileName)
			end
			return
		end

		self:OpenFolder(node:GetFolder())
	end

	divider:SetLeft(tree)
	self.Tree = tree
	local list = self:Add("DListView")
	list:SetPaintBackground(false)
	list:SetMultiSelect(false)
	local icon_column = addColumn(list, "")
	icon_column:SetMinWidth(16)
	icon_column:SetWidth(16)
	icon_column:SetMaxWidth(16)
	addColumn(list, "Name")
	addColumn(list, "Date Modified")
	addColumn(list, "Size"):SetWidth(20)
	divider:SetRight(list)
	self.List = list
	list.DoDoubleClick = function(_, lineId, line)
		if line.IsFolder then
			self:OpenFolder(line.Fullpath)
		elseif self.SaveMode then
			self.FileNameEntry:SetText(line:GetColumnText(2))
			self:Save()
		elseif self.OnSelected then
			self:OnSelected(line.Fullpath)
		end
	end

	list.OnRowSelected = function(_, lineId, line)
		if self.SaveMode and not line.IsFolder then self.FileNameEntry:SetText(line:GetColumnText(2)) end
	end
	list.OnMousePressed = function(_, keyCode)
		if keyCode ~= MOUSE_RIGHT then return end
		local menu = DermaMenu()
		menu:SetSkin("Noir")
		AddMenuOption(menu, "Refresh", function() self:SetPath(self.Path, self.Folder) end, "icon16/arrow_refresh.png")
		local path, _ = Noir.Utils.FixFilePath(self.Path, self.Folder)
		if path ~= "DATA" or self:IsRemote() then
			menu:Open()
			return
		end

		menu:AddSpacer():SetTall(10)
		AddMenuOption(menu, "New Folder", function()
			Derma_StringRequest("New Folder", "New folder name", "New Folder", function(text)
				local _, folder = Noir.Utils.FixFilePath(self.Path, self.Folder .. "/" .. text)
				file.CreateDir(string.Trim(folder))
				self:SetPath(self.Path, self.Folder)
			end):SetSkin("Noir")
		end, "icon16/folder_add.png")

		menu:Open()
	end

	list.OnRowRightClick = function(_, lineId, line)
		local menu = DermaMenu()
		menu:SetSkin("Noir")
		AddMenuOption(menu, "Refresh", function() self:SetPath(self.Path, self.Folder) end, "icon16/arrow_refresh.png")
		local path, fileName = Noir.Utils.FixFilePath(self.Path, line.Fullpath)
		if path ~= "DATA" or self:IsRemote() then
			menu:Open()
			return
		end

		menu:AddSpacer():SetTall(10)
		AddMenuOption(menu, "New Folder", function()
			Derma_StringRequest("New Folder", "New folder name", "New Folder", function(text)
				local _, folder = Noir.Utils.FixFilePath(self.Path, self.Folder .. "/" .. text)
				file.CreateDir(string.Trim(folder))
				self:SetPath(self.Path, self.Folder)
			end):SetSkin("Noir")
		end, "icon16/folder_add.png")

		menu:AddSpacer():SetTall(10)
		AddMenuOption(menu, "Delete", function()
			if line.IsFolder then
				Derma_Query("Dou you want to delete `" .. fileName .. "` and all of its contents", "Delete?", "Yes", function()
					recursiveDelete(fileName)
					self:SetPath(self.Path, self.Folder)
				end, "No"):SetSkin("Noir")
			else
				Derma_Query("Dou you want to delete `" .. fileName .. "`?", "Delete?", "Yes", function()
					file.Delete(fileName)
					list:RemoveLine(lineId)
				end, "No"):SetSkin("Noir")
			end
		end, "icon16/delete.png")

		menu:AddSpacer():SetTall(10)
		AddMenuOption(menu, "Rename", function()
			Derma_StringRequest("Rename", "New file name", string.GetFileFromFilename(fileName), function(text)
				file.Rename(fileName, string.Trim(self.Folder .. "/" .. text, "/"))
				self:SetPath(self.Path, self.Folder)
			end):SetSkin("Noir")
		end, "icon16/tag_blue.png")

		menu:Open()
	end

	local saveFilePanel = self:Add("DPanel")
	saveFilePanel:SetBackgroundColor(Color(40, 40, 40))
	saveFilePanel:Dock(BOTTOM)
	saveFilePanel:SetTall(108)
	self.SaveFilePanel = saveFilePanel
	local function labelledRow(text, topMargin)
		local row = saveFilePanel:Add("DPanel")
		row:Dock(TOP)
		row:SetTall(24)
		row:DockMargin(14, topMargin, 14, 0)
		row:SetPaintBackground(false)
		local label = row:Add("DLabel")
		label:Dock(LEFT)
		label:SetWide(70)
		label:SetText(text)
		label:SetTextColor(Color(200, 200, 200))
		return row
	end

	-- Doubles as "where am I" and a jump list: a save almost always belongs next to
	-- something already open, so those folders are the suggestions.
	local folderRow = labelledRow("Folder:", 10)
	local folderCombo = folderRow:Add("DComboBox")
	folderCombo:SetSkin("Noir")
	folderCombo:Dock(FILL)
	folderCombo:SetSortItems(false)
	folderCombo:SetTextColor(Color(200, 200, 200))
	folderCombo:SetTooltip("Folders your open files live in. Only the data folder is writable.")
	folderCombo.OnSelect = function(_, _, _, folder)
		if folder and folder ~= self.Folder then self:OpenFolder(folder) end
	end

	self.FolderCombo = folderCombo
	local nameRow = labelledRow("File name:", 8)
	local fileNameEntry = nameRow:Add("DTextEntry")
	fileNameEntry:Dock(FILL)
	fileNameEntry:SetText("")
	fileNameEntry.GetAutoComplete = function(_, text)
		local suggestions = {}
		local files = file.Find(self.Folder ~= "" and self.Folder .. "/*" or "*", self.Path)
		for _, v in pairs(files or {}) do
			if string.StartWith(v, text) then table.insert(suggestions, v) end
		end
		return suggestions
	end

	self.FileNameEntry = fileNameEntry
	local buttonRow = saveFilePanel:Add("DPanel")
	buttonRow:Dock(TOP)
	buttonRow:SetTall(24)
	buttonRow:DockMargin(14, 8, 14, 0)
	buttonRow:SetPaintBackground(false)
	local saveButton = buttonRow:Add("DButton")
	saveButton:SetText("Save")
	saveButton:Dock(RIGHT)
	saveButton:SetWide(80)
	saveButton.DoClick = function() self:Save() end
	local cancelButton = buttonRow:Add("DButton")
	cancelButton:SetText("Cancel")
	cancelButton:Dock(RIGHT)
	cancelButton:DockMargin(0, 0, 6, 0)
	cancelButton:SetWide(80)
	cancelButton.DoClick = function() if self.OnCancel then self:OnCancel() end end
	self:SetSaveMode(false)
	self.FilesQueue = {}
	self.QueueIndex = 1
	self.StatQueue = {}
	self.StatIndex = 1
	list:SetKeyboardInputEnabled(true)
	list:RequestFocus()
	list.OnKeyCodePressed = Noir.Debug
end

function PANEL:Save()
	local folder = self.Folder
	if self.Path ~= "DATA" then
		if self.Path == "GAME" and folder:StartWith("data") then
			folder = folder:sub(5)
		else
			Derma_Message("Cant save file outside data folder", "Error", "Ok"):SetSkin("Noir")
			return
		end
	end

	local filename = self.FileNameEntry:GetText()
	local extension = string.GetExtensionFromFilename(filename)
	if not extension or not self.AllowedExtensions[extension] then
		Derma_Message("Cant save file this this extension", "Error", "Ok"):SetSkin("Noir")
		return
	end

	local fullpath = (folder .. "/" .. filename):Trim("/")
	Noir.Debug("FileBrowserSave", folder, filename, fullpath)
	if file.Exists(fullpath, "DATA") then
		Derma_Query("File already exists, replace it?", "File exists", "Yes", function()
			if self.OnSave then self:OnSave(fullpath) end
		end, "No"):SetSkin("Noir")
		return
	end

	if self.OnSave then self:OnSave(fullpath) end
end

function PANEL:SetSaveMode(enable)
	self.SaveMode = enable
	self.SaveFilePanel:SetVisible(enable)
	if IsValid(self.RealmCombo) then self.RealmCombo:SetVisible(not enable) end
	if enable then self:RefreshSaveFolders() end
end

function PANEL:RefreshSaveFolders()
	if not IsValid(self.FolderCombo) then return end
	self.FolderCombo:Clear()
	for _, suggestion in ipairs(Browser.SaveFolderSuggestions()) do
		self.FolderCombo:AddChoice(suggestion.label, suggestion.value)
	end

	self:UpdateFolderCombo()
end

function PANEL:UpdateFolderCombo()
	if not IsValid(self.FolderCombo) then return end
	self.FolderCombo:SetValue(Browser.FolderLabel(self.Folder))
end

function PANEL:QueueEntry(name, isFolder, fullpath)
	table.insert(self.FilesQueue, {
		name = name,
		isFolder = isFolder,
		fullpath = fullpath
	})
end

-- Row creation only. A remote listing already carries whatever stats the responder
-- had time for, so those are free here; a local one defers them to StatEntryLine,
-- because file.Time/file.Size on a path like GAME search every mounted location and
-- cost several times what building the row does.
function PANEL:AddEntryLine(entry)
	local icon = vgui.Create("DImage", self.List)
	icon:SetImage(entry.isFolder and "icon16/folder.png" or "icon16/page.png")
	local line = self.List:AddLine(icon, entry.name, "", "")
	line.Fullpath = entry.fullpath
	line.IsFolder = entry.isFolder
	line.Icon = icon
	line.Columns[1].Value = entry.isFolder and "folder" or "file"
	if not self:IsRemote() then
		entry.line = line
		table.insert(self.StatQueue, entry)
		return line
	end

	-- Anything the responder skipped stays blank rather than lying about it.
	local stat = self.Stats and self.Stats[entry.name]
	if stat then
		line:SetColumnText(3, (stat.time or 0) > 1 and os.date("%x %R", stat.time) or "N/A")
		if not entry.isFolder then line:SetColumnText(4, (stat.size or 0) ~= 0 and string.NiceSize(stat.size) or "N/A") end
	end

	return line
end

function PANEL:StatEntryLine(entry)
	local line = entry.line
	if not IsValid(line) then return end
	local time = file.Time(entry.fullpath, self.Path) or 0
	line:SetColumnText(3, time > 1 and os.date("%x %R", time) or "N/A")
	if entry.isFolder then return end
	local size = file.Size(entry.fullpath, self.Path) or 0
	line:SetColumnText(4, size ~= 0 and string.NiceSize(size) or "N/A")
	if size == 0 and IsValid(line.Icon) then line.Icon:SetImage("icon16/page_error.png") end
end

function PANEL:Think()
	local queue, stats = self.FilesQueue, self.StatQueue
	local total = #queue
	local rowsLeft = self.QueueIndex <= total
	if not rowsLeft and self.StatIndex > #stats then return end
	local deadline = SysTime() + self.QueueBudget
	local added = 0
	while self.QueueIndex <= total do
		if added >= self.QueueMinPerFrame and SysTime() >= deadline then break end
		self:AddEntryLine(queue[self.QueueIndex])
		self.QueueIndex = self.QueueIndex + 1
		added = added + 1
	end

	if rowsLeft then
		-- Rows appear in visible chunks rather than one slow trickle, and the full-list
		-- layout is paid a few times a second instead of every frame.
		if self.QueueIndex > total or RealTime() >= (self.NextListLayout or 0) then
			self.NextListLayout = RealTime() + self.ListLayoutInterval
			self.List:SetDirty(true)
			self.List:InvalidateLayout()
		else
			self.List:SetDirty(false)
		end

		return
	end

	-- Second pass, on whatever budget is left once every row exists: the list is
	-- already usable and navigable while the date/size columns catch up.
	while self.StatIndex <= #stats and SysTime() < deadline do
		self:StatEntryLine(stats[self.StatIndex])
		self.StatIndex = self.StatIndex + 1
	end
end

function PANEL:IsRemote()
	return Noir.FileBrowse.IsRemote(self.Realm)
end

function PANEL:SetStatus(text)
	if IsValid(self.StatusLabel) then self.StatusLabel:SetText(text or "") end
end

-- `listing` is an already-fetched FileBrowse list result for this exact folder --
-- SetPath passes the tree root's, which is the same call the list would make.
function PANEL:OpenFolder(folder, listing)
	self.List:Clear()
	self.List:ClearSelection()
	self.List.VBar:SetScroll(0)
	self.Folder = folder
	self.FilesQueue = {}
	self.QueueIndex = 1
	self.StatQueue = {}
	self.StatIndex = 1
	self.NextListLayout = 0
	self.Stats = nil
	self:UpdateFolderCombo()
	if folder ~= "" then
		local pathSplit = string.Split(folder, "/")
		table.remove(pathSplit)
		local icon = vgui.Create("DImage", self.List)
		icon:SetImage("icon16/arrow_up.png")
		local line = self.List:AddLine(icon, "..", "", "")
		line.Fullpath = #pathSplit == 0 and "" or table.concat(pathSplit, "/")
		line.IsFolder = true
		line.Up = true
		line.Columns[1].Value = "_up"
	end

	-- Mirrors the listing in the tree, expanding one level per populate.
	if IsValid(self.TreeRoot) then Noir.FileTree.Expand(self.TreeRoot, folder) end
	-- A remote listing lands a round trip later, so guard against the folder having
	-- moved on (or the panel being gone) by the time it does.
	local token = (self.FolderToken or 0) + 1
	self.FolderToken = token
	local function apply(result)
		if not IsValid(self) or self.FolderToken ~= token then return end
		if not result.ok then
			self:SetStatus("Listing failed: " .. tostring(result.error))
			return
		end

		self.Stats = result.stats
		for _, v in ipairs(result.folders or {}) do
			self:QueueEntry(v, true, folder ~= "" and folder .. "/" .. v or v)
		end

		for _, v in ipairs(result.files or {}) do
			self:QueueEntry(v, false, folder ~= "" and folder .. "/" .. v or v)
		end

		self:SetStatus(Format("%s  %s  (%d items)", Noir.FileBrowse.RealmLabel(self.Realm), self.Path, #result.folders + #result.files))
	end

	if listing then
		apply(listing)
	else
		self:SetStatus("Listing...")
		Noir.FileBrowse.Send(self.Realm, {
			mode = "list",
			pathID = self.Path,
			folder = folder,
			wildcard = "*",
			showFiles = true,
			stats = self:IsRemote()
		}, apply)
	end

	if self.OnFolder then self:OnFolder(folder) end
end

function PANEL:SetPath(path, folder, realm)
	folder = folder or ""
	self.Path = path
	self.Folder = folder
	self.Realm = realm or self.Realm or "self"
	self.List:Clear()
	self.List:ClearSelection()
	self.List.VBar:SetScroll(0)
	if IsValid(self.RealmCombo) then self.RealmCombo:SetValue(Noir.FileBrowse.RealmLabel(self.Realm)) end
	local label = self:IsRemote() and Format("%s: %s", Noir.FileBrowse.RealmLabel(self.Realm), path) or path
	self:SetStatus("Listing...")
	self.TreeRoot = Noir.FileTree.SetRoot(self.Tree, {
		pathID = path,
		folder = "",
		label = label,
		realm = self.Realm,
		-- Folders only: the list pane next to it is what shows files, and on a root
		-- like GAME that is ~530 tree nodes nobody looks at.
		showFiles = false,
		onReady = function(root)
			-- Opening at the root means the tree just fetched exactly this listing.
			if IsValid(self) and self.Folder == "" then self:OpenFolder("", Noir.FileTree.TakeListing(root, "", self.Realm)) end
		end
	})

	if folder ~= "" then self:OpenFolder(folder) end
end

-- Switching realm keeps the current path and folder, which is usually what you want
-- when comparing the same tree on both sides.
function PANEL:SetRealm(realm)
	if self.Realm == realm then return end
	self:SetPath(self.Path, self.Folder, realm)
end

vgui.Register("NoirFileBrowser", PANEL, "EditablePanel")
Browser.LastFolder = {}
-- Keyed by realm too, so flipping Local/Server doesn't drop you into the other
-- realm's last folder.
local function folderKey(realm, path)
	return Noir.FileBrowse.RealmLabel(realm) .. "/" .. tostring(path)
end

function Browser.FolderLabel(folder)
	folder = string.Trim(folder or "", "/")
	return folder == "" and "data/" or "data/" .. folder
end

-- The configured Save As starting folder, or nil to reopen wherever the last save
-- went. A second return explains a folder that was set but doesn't exist, rather than
-- silently ignoring the setting.
function Browser.DefaultSaveFolder()
	local configured = Noir.Dashboard and Noir.Dashboard.Get("Editor", "saveDefaultFolder")
	if not isstring(configured) or configured == "" then return nil end
	local _, folder = Noir.Utils.FixFilePath("DATA", configured)
	folder = string.Trim(folder, "/")
	if folder == "" or file.IsDir(folder, "DATA") then return folder end
	return nil, Format("Default save folder %s does not exist", Browser.FolderLabel(folder))
end

-- Only DATA is writable, so the suggestions are the data-relative folders of the open
-- file-backed tabs -- the places a save realistically belongs -- plus the configured
-- default and the data root. Non-existent and remote ones are dropped.
function Browser.SaveFolderSuggestions()
	local seen, out = {}, {}
	local function add(folder, note)
		folder = string.Trim(folder or "", "/")
		if seen[folder] then return end
		if folder ~= "" and not file.IsDir(folder, "DATA") then return end
		seen[folder] = true
		local label = Browser.FolderLabel(folder)
		table.insert(out, {
			label = note and Format("%s  (%s)", label, note) or label,
			value = folder
		})
	end

	-- Single-assigned so DefaultSaveFolder's second return can't land in `note`, and
	-- nil-guarded so an unset default doesn't label the data root as one.
	local configured = Browser.DefaultSaveFolder()
	if configured then add(configured, "default") end
	for _, session in ipairs((Noir.Editor and Noir.Editor.Sessions) or {}) do
		if session.file and not Noir.FileBrowse.IsRemote(session.realm) then
			local path, name = Noir.Utils.FixFilePath(session.file[1], session.file[2])
			if path == "DATA" then add(string.GetPathFromFilename(name), "open file") end
		end
	end

	local lastSaved = Browser.LastFolder[folderKey("self", "DATA")]
	if lastSaved then add(lastSaved, "last saved") end
	add("")
	return out
end

function Browser.Show(path, startFolder, realm)
	local frame = Noir.Utils.CreateNoirBorderlessFrame(300, 300)

	frame:SetSize(600, 400)
	frame:Center()
	frame:SetTitle("File browser")
	local browser = frame:Add("NoirFileBrowser")
	browser:Dock(FILL)
	realm = realm or "self"
	if not startFolder then startFolder = Browser.LastFolder[folderKey(realm, path)] end
	browser:SetPath(path, startFolder, realm)
	browser.OnFolder = function(_, fullpath) Browser.LastFolder[folderKey(browser.Realm, browser.Path)] = fullpath end
	frame.Browser = browser
	frame.Tree = browser.Tree
	frame.List = browser.List
	return frame
end

function Browser.Open(closeOnSelect, realm)
	if IsValid(Browser.Frame) then
		if Noir.DEBUG then
			Browser.Frame:Remove()
		else
			Browser.Frame:Show()
			Browser.Frame:MakePopup()
			if realm then Browser.Frame.Browser:SetRealm(realm) end
			return Browser.Frame
		end
	end

	Browser.Frame = Browser.Show("GAME", nil, realm)
	Browser.Frame.Browser.OnSelected = function(browser, fullpath)
		if not Noir.Editor.IsReady then return end
		Noir.Editor.Show()
		Noir.Editor.OpenFile(browser.Path, fullpath, browser.Realm)
		if closeOnSelect then Browser.Frame:Close() end
	end
	return Browser.Frame
end

function Browser.SaveDialog(fileName, onSave, onCancel)
	local startFolder, problem = Browser.DefaultSaveFolder()
	local frame = Browser.Show("DATA", startFolder)
	frame.Browser:SetSaveMode(true)
	-- After SetSaveMode, whose listing would otherwise overwrite the warning.
	if problem then frame.Browser:SetStatus(problem) end
	frame.Browser.FileNameEntry:SetText(fileName)
	frame.Browser.OnSave = function(_, fullpath)
		-- Closing fires OnClose, which is the cancel path -- a successful save must not
		-- report a cancel first. "Save all" advances on every callback, so it would
		-- skip the next file. A no-op rather than nil: DFrame:Close calls it blind.
		frame.OnClose = function() end
		frame:Close()
		onSave(fullpath)
	end

	frame.Browser.OnCancel = function()
		frame:Close()
		onCancel()
	end

	frame.OnClose = onCancel
	return frame
end

concommand.Add("noir_showbrowser", function(ply, cmd, args) Browser.Open() end)
