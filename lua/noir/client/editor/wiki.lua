local Editor = Noir.Editor or {}
Noir.Editor = Editor
Editor.Wiki = Editor.Wiki or {}
local Wiki = Editor.Wiki

Wiki.Base = "https://wiki.facepunch.com/gmod/"
Wiki.Home = Wiki.Base

-- Only /gmod: the same host serves the s&box wiki, which is none of our business.
local WIKI_URL = "^https?://wiki%.facepunch%.com/gmod"

function Wiki.IsWikiURL(url)
	return isstring(url) and string.find(string.lower(url), WIKI_URL) ~= nil
end

local SOURCE_REPO = "^https?://github%.com/facepunch/garrysmod/blob/[^/]+/"

-- A wiki "View source" link points into Facepunch/garrysmod on GitHub, whose repo paths
-- are the garrysmod folder itself -- which is exactly what the GAME search path is rooted
-- at, so the file is already on disk. The ref is master or a commit sha, and a few wiki
-- entries double the prefix up ("lua/menu//garrysmod/lua/menu/mainmenu.lua"), so the path
-- is taken from the last `garrysmod/` rather than the first.
function Wiki.SourcePath(url)
	if not isstring(url) then return nil end
	if not string.find(string.lower(url), SOURCE_REPO) then return nil end
	local rest = string.match(string.match(url, "^[^#%?]*"), "/blob/[^/]+/(.*)$")
	if not rest or rest == "" then return nil end
	-- Required, not optional: only the repo's garrysmod folder is the GAME root, and the
	-- game ships files of its own at paths like README.md that a repo-root link would
	-- otherwise resolve onto.
	local path = string.match(rest, ".*garrysmod/(.+)$")
	if not path then return nil end
	-- "#L552-L566" and "#L552" both start at the first number.
	return path, tonumber(string.match(url, "#L(%d+)"))
end

-- True when the link was taken. A path we can't actually read belongs in the browser --
-- the link may point at a file this build doesn't ship, or at a newer commit.
function Wiki.OpenSource(url)
	if not Wiki.SourceLinks() then return false end
	local path, line = Wiki.SourcePath(url)
	if not path then return false end
	if not Noir.Utils.FileReadable("GAME", path) then return false end
	Editor.Show()
	if not Editor.IsReady then
		table.insert(Editor.PendingOnReady, function() Wiki.OpenSource(url) end)
		return true
	end

	-- OpenFile is synchronous and RunJS is FIFO, so the goto queues after the session
	-- swap and lands on the right model.
	Editor.OpenFile("GAME", path)
	if line then Editor.MonacoPanel:GotoLine(line) end
	return true
end

-- Anything Noir won't show itself: a source link if it resolves, the browser otherwise.
function Wiki.RouteExternal(url)
	if Wiki.OpenSource(url) then return end
	Wiki.OpenExternal(url)
end

-- The wiki's own search, which lands straight on the page when the query names one and
-- shows results when it doesn't -- so typed input never has to guess at a page path.
function Wiki.SearchURL(query)
	return Wiki.Base .. "~search?q=" .. Noir.Utils.URLEncode(query)
end

-- Accepts what a user types as well as a real link: a host- or scheme-relative link
-- resolves against the host, anything that isn't a URL at all is handed to the search.
function Wiki.Normalize(url)
	if not isstring(url) then return nil end
	url = string.Trim(url)
	if url == "" then return nil end
	if string.find(url, "^//") then return "https:" .. url end
	if string.find(url, "^/") then return "https://wiki.facepunch.com" .. url end
	if string.find(url, "^wiki%.facepunch%.com") then return "https://" .. url end
	if not string.find(url, "^%a[%w%+%-%.]*://") then return Wiki.SearchURL(url) end
	return url
end

-- "https://wiki.facepunch.com/gmod/Entity:SetPos" -> "Entity:SetPos".
function Wiki.PageFromURL(url)
	local page = string.match(url or "", "^https?://[^/]+/gmod/?([^?#]*)")
	if not page or page == "" then return "Home" end
	if page == "~search" then
		local query = string.match(url, "[%?&]q=([^&#]*)")
		return "Search: " .. Noir.Utils.URLDecode(query or "")
	end

	return Noir.Utils.URLDecode(page)
end

-- The fragment is the same page, so two tabs are never opened for one.
local function canonical(url)
	return string.match(url or "", "^[^#]*") or ""
end

local function uniqueName(base, session)
	local name = base
	local i = 1
	while Editor.SessionsByName[name] and Editor.SessionsByName[name] ~= session do
		i = i + 1
		name = base .. " (" .. i .. ")"
	end

	return name
end

function Wiki.TabName(url, session)
	return uniqueName("Wiki: " .. Wiki.PageFromURL(url), session)
end

-- The tab name follows the page, so a wiki tab always says where it is. Renaming goes
-- through Session.Rename so SessionsByName and the active-session config stay in step.
function Wiki.SetSessionURL(session, url)
	session.url = url
	local name = Wiki.TabName(url, session)
	if name == session.name then
		Editor.Session.Update(session.name)
	else
		Editor.Session.Rename(session.name, name)
	end

	Editor.Storage.QueueSave()
end

function Wiki.Enabled()
	if not Noir.Dashboard then return true end
	return Noir.Dashboard.Get("Editor", "wikiInEditor") ~= false
end

function Wiki.ReuseTab()
	if not Noir.Dashboard then return true end
	return Noir.Dashboard.Get("Editor", "wikiReuseTab") ~= false
end

function Wiki.SourceLinks()
	if not Noir.Dashboard then return true end
	return Noir.Dashboard.Get("Editor", "wikiSourceLinks") ~= false
end

function Wiki.IsWikiSession(session)
	return session ~= nil and session.sessionType == Editor.SessionType.Wiki
end

function Wiki.FindSession(url)
	url = canonical(url)
	for _, session in ipairs(Editor.Sessions) do
		if Wiki.IsWikiSession(session) and canonical(session.url) == url then return session end
	end
end

-- The active wiki tab if there is one, else the first open one.
function Wiki.GetReuseSession()
	if Wiki.IsWikiSession(Editor.ActiveSession) then return Editor.ActiveSession end
	for _, session in ipairs(Editor.Sessions) do
		if Wiki.IsWikiSession(session) then return session end
	end
end

function Wiki.OpenExternal(url)
	gui.OpenURL(url)
end

-- Open `url` as a wiki tab. A page that's already open is activated rather than
-- duplicated; otherwise the existing wiki tab navigates (unless the user turned that
-- off) and a new one is opened only when there is none.
function Wiki.Open(url)
	url = Wiki.Normalize(url)
	if not url then return false end
	if not Wiki.IsWikiURL(url) then
		Wiki.OpenExternal(url)
		return false
	end

	Editor.Show()
	-- Tabs only exist once Monaco has built the frame.
	if not Editor.IsReady then
		table.insert(Editor.PendingOnReady, function() Wiki.Open(url) end)
		return true
	end

	local existing = Wiki.FindSession(url)
	if existing then
		Editor.Tab.SetActive(existing.name)
		if IsValid(existing.WikiPanel) then existing.WikiPanel:Navigate(url) end
		return true
	end

	local reuse = Wiki.ReuseTab() and Wiki.GetReuseSession()
	if reuse and IsValid(reuse.WikiPanel) then
		Editor.Tab.SetActive(reuse.name)
		reuse.WikiPanel:Navigate(url)
		return true
	end

	local session = Editor.Tab.Open({
		name = Wiki.TabName(url),
		code = "",
		SavedCode = "",
		sessionType = Editor.SessionType.Wiki,
		url = url
	})

	Editor.Tab.SetActive(session.name)
	return true
end

-- Menu/concommand entry point: focus the open wiki tab, or open `page` (the wiki home
-- when none is given).
function Wiki.Show(page)
	if page and page ~= "" then return Wiki.Open(page) end
	local existing = Wiki.GetReuseSession()
	if existing and Editor.IsReady then
		Editor.Show()
		Editor.Tab.SetActive(existing.name)
		return true
	end

	return Wiki.Open(Wiki.Home)
end

-- True when Noir showed the link itself. Called by Editor.OpenURL, which is where every
-- URL our web views hand back is routed.
function Wiki.Intercept(url)
	if Wiki.OpenSource(url) then return true end
	if not Wiki.Enabled() then return false end
	if not Wiki.IsWikiURL(url) then return false end
	return Wiki.Open(url)
end

local PANEL = {}
PANEL.Base = "EditablePanel"
local BAR_HEIGHT = 24

function PANEL:AddBarButton(icon, tooltip, onClick)
	local btn = self.Bar:Add("DImageButton")
	btn:SetImage(icon)
	btn:SetSize(16, 16)
	btn:Dock(LEFT)
	btn:DockMargin(0, 2, 4, 2)
	btn:SetTooltip(tooltip)
	btn.DoClick = onClick
	return btn
end

function PANEL:Init()
	self:SetPaintBackgroundEnabled(true)
	local bar = self:Add("DPanel")
	bar:Dock(TOP)
	bar:SetTall(BAR_HEIGHT)
	bar:DockPadding(4, 2, 4, 2)
	bar.Paint = function(_, w, h)
		surface.SetDrawColor(45, 45, 45)
		surface.DrawRect(0, 0, w, h)
	end

	self.Bar = bar
	Editor.WireFrameDrag(bar)
	self:AddBarButton("icon16/arrow_left.png", "Back", function() self.HTMLPanel:GoBack() end)
	self:AddBarButton("icon16/arrow_right.png", "Forward", function() self.HTMLPanel:GoForward() end)
	self:AddBarButton("icon16/arrow_refresh.png", "Reload", function() self.HTMLPanel:Refresh() end)
	self:AddBarButton("icon16/house.png", "Wiki home", function() self:Navigate(Wiki.Home) end)
	-- Docked before the address entry: a FILL docked first would leave it no room.
	local external = bar:Add("DImageButton")
	external:SetImage("icon16/world_go.png")
	external:SetSize(16, 16)
	external:Dock(RIGHT)
	external:DockMargin(4, 2, 0, 2)
	external:SetTooltip("Open in your browser")
	external.DoClick = function() Wiki.OpenExternal(self.CurrentURL or Wiki.Home) end
	local address = bar:Add("DTextEntry")
	address:Dock(FILL)
	address:DockMargin(4, 0, 4, 0)
	address:SetSkin("Noir")
	address:SetUpdateOnType(false)
	address:SetTooltip("A URL, or anything to search the wiki for -- e.g. RunStringEx")
	address.OnEnter = function(entry) self:Navigate(entry:GetValue()) end
	self.Address = address
	local html = self:Add("DHTML")
	html:Dock(FILL)
	html:SetAllowLua(false)
	self.HTMLPanel = html
	Editor.WireFocusAlpha(html)
	html.OnBeginLoadingDocument = function(_, url) self:OnNavigated(url) end
	-- A target="_blank" link opens a child view we have nowhere to put, so take the
	-- URL and route it ourselves.
	html.OnChildViewCreated = function(_, _, targetURL) self:Navigate(targetURL) end
end

function PANEL:SetSession(session)
	self.Session = session
	self:Navigate(session.url or Wiki.Home)
end

function PANEL:Navigate(url)
	url = Wiki.Normalize(url)
	if not url then return end
	if not Wiki.IsWikiURL(url) then return Wiki.RouteExternal(url) end
	self.HTMLPanel:OpenURL(url)
	self:OnNavigated(url)
end

-- Both our own navigation and any link clicked inside the page land here.
function PANEL:OnNavigated(url)
	if not isstring(url) or url == "" or url == "about:blank" then return end
	if not Wiki.IsWikiURL(url) then
		-- The navigation hasn't committed yet, so the current page stays put.
		self.HTMLPanel:StopLoading()
		Wiki.RouteExternal(url)
		return
	end

	if url == self.CurrentURL then return end
	self.CurrentURL = url
	self.Address:SetValue(Wiki.PageFromURL(url))
	-- Equal on the restore path, where renaming would only fight the persisted name.
	if self.Session and self.Session.url ~= url then Wiki.SetSessionURL(self.Session, url) end
end

vgui.Register("NoirWikiTab", PANEL, "EditablePanel")

-- Driven by the wiki tab type's Build, for both live create and session restore.
function Wiki.BuildPanel(session, parent)
	parent = parent or Editor.Frame
	if not IsValid(parent) then return end
	local panel = vgui.Create("NoirWikiTab", parent)
	panel:DockMargin(0, 0, -5, -5)
	panel:Dock(FILL)
	panel:SetVisible(false)
	session.WikiPanel = panel
	panel:SetSession(session)
	return panel
end

-- A bespoke panel tab: a web page is none of the Monaco document capabilities.
Editor.TabTypes.Register(Editor.SessionType.Wiki, {
	caps = {},
	Icon = function() return "icon16/book_open.png" end,
	Build = function(session, parent) Wiki.BuildPanel(session, parent) end,
	Activate = function(session)
		if IsValid(session.WikiPanel) then
			session.WikiPanel:SetVisible(true)
			session.WikiPanel:RequestFocus()
		end
	end,
	Deactivate = function(session)
		if IsValid(session.WikiPanel) then session.WikiPanel:SetVisible(false) end
	end,
	Destroy = function(session)
		if IsValid(session.WikiPanel) then session.WikiPanel:Remove() end
		session.WikiPanel = nil
	end,
	SetAlpha = function(session, alpha)
		if IsValid(session.WikiPanel) then session.WikiPanel:SetAlpha(alpha) end
	end,
	ContextMenu = function(menu, session)
		Noir.Utils.AddMenuOption(menu, "Open in browser", function()
			Wiki.OpenExternal(session.url or Wiki.Home)
		end, "icon16/world_go.png")

		Noir.Utils.AddMenuOption(menu, "Copy page URL", function()
			SetClipboardText(session.url or Wiki.Home)
		end, "icon16/page_copy.png")

		Noir.Utils.AddMenuOption(menu, "Reload", function()
			if IsValid(session.WikiPanel) then session.WikiPanel.HTMLPanel:Refresh() end
		end, "icon16/arrow_refresh.png")
	end
})

concommand.Add("noir_wiki", function(_, _, args) Wiki.Show(table.concat(args, " ")) end)
