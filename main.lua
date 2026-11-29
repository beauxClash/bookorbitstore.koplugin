--[[--
Store for BookOrbit: your BookOrbit library as a book store in KOReader.

Adds an entry to the Search and Tools menus and a gesture action, which a
launcher plugin can also put on its own tab bar. It browses, downloads and requests
books. It syncs nothing: no progress, highlights or statistics.
]]

local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffiUtil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local md5 = require("ffi/sha2").md5
local util = require("util")
local _ = require("gettext")
local T = ffiUtil.template

local Client = require("bookorbitstore_client")
local Store = require("bookorbitstore_ui")

local BookOrbitStore = WidgetContainer:extend{
    name = "bookorbitstore",
    is_doc_only = false,
}

function BookOrbitStore:init()
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/bookorbit_store.lua")
    self:migrateLogin()
    self.store = Store.new(self)
    self.ui.menu:registerToMainMenu(self)
    Dispatcher:registerAction("bookorbit_store_open", {
        category = "none", event = "OpenBookOrbitStore", title = _("Store for BookOrbit"),
        general = true,
    })
end

-- Under Search and under Tools. The first entry is keyed by the plugin's name,
-- which is how launcher plugins (ZenUI's "plugin" tabs, for one) find it.
function BookOrbitStore:addToMainMenu(menu_items)
    local open = function() self:onOpenBookOrbitStore() end
    menu_items.bookorbitstore = { text = _("Store for BookOrbit"), sorting_hint = "search", callback = open }
    menu_items.bookorbitstore_tools = { text = _("Store for BookOrbit"), sorting_hint = "tools", callback = open }
end

function BookOrbitStore:onOpenBookOrbitStore()
    self.store:showHome()
    return true
end

-- Settings -------------------------------------------------------------------

-- The server and KOReader login are shared by the BookOrbit plugins (this one,
-- Sync for BookOrbit and BookOrbit's official plugin), in G_reader_settings
-- "bookorbit": server_url, username, userkey. The request API key is the
-- store's own.
function BookOrbitStore:login()
    local shared = G_reader_settings:readSetting("bookorbit") or {}
    return { server_url = shared.server_url, username = shared.username, userkey = shared.userkey }
end

-- Keeps whatever else another BookOrbit plugin stores under the same key.
function BookOrbitStore:saveLogin(login)
    local shared = G_reader_settings:readSetting("bookorbit") or {}
    shared.server_url, shared.username, shared.userkey = login.server_url, login.username, login.userkey
    G_reader_settings:saveSetting("bookorbit", shared)
    G_reader_settings:flush()
end

-- Earlier versions kept the login in the store's own settings: move it over
-- once, unless another plugin already signed in.
function BookOrbitStore:migrateLogin()
    local own = self.settings:readSetting("server_url")
    if not own then return end
    if not self:login().server_url then
        self:saveLogin{ server_url = own, username = self.settings:readSetting("username"),
                        userkey = self.settings:readSetting("userkey") }
    end
    for _i, key in ipairs({ "server_url", "username", "userkey" }) do self.settings:delSetting(key) end
    self.settings:flush()
end

function BookOrbitStore:client()
    local login = self:login()
    login.api_key = self.settings:readSetting("api_key")
    return Client.new(login)
end

function BookOrbitStore:downloadDir()
    local dir = self.settings:readSetting("download_dir")
        or G_reader_settings:readSetting("download_dir")
        or G_reader_settings:readSetting("home_dir")
        or Device.home_dir
        or lfs.currentdir()
    return (dir:gsub("/+$", ""))
end

-- Downloads ------------------------------------------------------------------

function BookOrbitStore:rememberDownload(book, path)
    local downloads = self.settings:readSetting("downloads") or {}
    downloads[tostring(book.id)] = {
        id = book.id, path = path, title = book.title, authors = book.authors, updated = book.updatedAt,
    }
    self.settings:saveSetting("downloads", downloads)
    self.settings:flush()
end

function BookOrbitStore:forgetDownload(id)
    local downloads = self.settings:readSetting("downloads") or {}
    downloads[tostring(id)] = nil
    self.settings:saveSetting("downloads", downloads)
    self.settings:flush()
end

function BookOrbitStore:onDevicePath(id)
    local entry = (self.settings:readSetting("downloads") or {})[tostring(id)]
    if entry and lfs.attributes(entry.path, "mode") == "file" then return entry.path end
end

-- Store books still on the device, by title. Deleted files drop out.
function BookOrbitStore:downloads()
    local list = {}
    for _i, entry in pairs(self.settings:readSetting("downloads") or {}) do
        if lfs.attributes(entry.path, "mode") == "file" then table.insert(list, entry) end
    end
    table.sort(list, function(a, b) return (a.title or ""):lower() < (b.title or ""):lower() end)
    return list
end

-- Settings screen ------------------------------------------------------------

function BookOrbitStore:showSettings()
    local login = self:login()
    local client = self:client()
    local items = {
        {
            text = _("Server and KOReader login"),
            mandatory = client:hasLogin() and login.username or _("not set"),
            callback = function() self:editLogin() end,
        },
        {
            text = _("Book requests"),
            mandatory = client:hasApiKey() and _("linked") or _("not linked"),
            callback = function() self:editRequests() end,
        },
        {
            text = _("Download folder"),
            mandatory = self:downloadDir():match("[^/]+$"),
            callback = function() self:editDownloadDir() end,
        },
        {
            text = _("Sign out of the store"),
            separator = true,
            callback = function() self:signOut() end,
        },
    }
    self.settings_menu = self.store:showList(_("Store settings"), items)
end

function BookOrbitStore:refreshSettings()
    if self.settings_menu then UIManager:close(self.settings_menu) end
    self:showSettings()
end

function BookOrbitStore:editLogin()
    local login = self:login()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("BookOrbit server"),
        fields = {
            { description = _("Server address"), text = login.server_url or "", hint = "https://books.example.com" },
            { description = _("KOReader username (BookOrbit: Settings → KOReader)"), text = login.username or "" },
            { description = _("KOReader password"), text = "", text_type = "password",
              hint = login.userkey and _("unchanged") or "" },
        },
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Sign in"), is_enter_default = true, callback = function()
                local f = dialog:getFields()
                local server = Client.normalizeServerUrl(f[1])
                local username = util.trim(f[2] or "")
                if not server then
                    UIManager:show(InfoMessage:new{ text = _("Enter the server address, starting with https://") })
                    return
                end
                local userkey = (f[3] ~= nil and f[3] ~= "") and md5(f[3]) or login.userkey
                if username == "" or not userkey then
                    UIManager:show(InfoMessage:new{ text = _("Enter the KOReader username and password.") })
                    return
                end
                UIManager:close(dialog)
                local candidate = Client.new{ server_url = server, username = username, userkey = userkey }
                self.store:call(_("Signing in…"), function() return candidate:checkLogin() end, function()
                    local base = server:gsub("/api/v1$", "")
                    if base ~= login.server_url then
                        self.settings:delSetting("api_key") -- a key belongs to one server
                    end
                    self:saveLogin{ server_url = base, username = username, userkey = userkey }
                    self.settings:flush()
                    UIManager:show(InfoMessage:new{ text = _("Signed in."), timeout = 2 })
                    self:refreshSettings()
                end)
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function BookOrbitStore:editRequests()
    local client = self:client()
    if not client.base then
        UIManager:show(InfoMessage:new{ text = _("Sign in to the server first.") })
        return
    end
    local login = self:login()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Link book requests"),
        fields = {
            { description = _("Your BookOrbit account (the web sign-in). It is used once to create an API key that can only make book requests; the password is not stored."),
              text = login.username or "", hint = _("Username") },
            { text = "", text_type = "password", hint = _("Password") },
        },
        buttons = {
            {
                { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
                { text = _("Link"), is_enter_default = true, callback = function()
                    local f = dialog:getFields()
                    local username, password = util.trim(f[1] or ""), f[2] or ""
                    if username == "" or password == "" then return end
                    UIManager:close(dialog)
                    local name = T(_("KOReader store (%1)"), Device.model or "device")
                    self.store:call(_("Linking…"), function() return client:createApiKey(username, password, name) end,
                        function(token) self:saveApiKey(token) end)
                end },
            },
            {
                { text = _("Enter an API key instead"), callback = function()
                    UIManager:close(dialog)
                    self:enterApiKey()
                end },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function BookOrbitStore:enterApiKey()
    local dialog
    dialog = InputDialog:new{
        title = _("BookOrbit API key"),
        description = _("Read and write access, with the Book requests permission."),
        input = "",
        input_hint = "bok_…",
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local key = util.trim(dialog:getInputText() or "")
                if key == "" then return end
                UIManager:close(dialog)
                local login = self:login()
                login.api_key = key
                local candidate = Client.new(login)
                self.store:call(_("Checking the key…"), function() return candidate:checkApiKey() end,
                    function() self:saveApiKey(key) end)
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function BookOrbitStore:saveApiKey(key)
    self.settings:saveSetting("api_key", key)
    self.settings:flush()
    UIManager:show(InfoMessage:new{ text = _("Book requests are linked."), timeout = 2 })
    self:refreshSettings()
end

function BookOrbitStore:editDownloadDir()
    require("ui/downloadmgr"):new{
        onConfirm = function(path)
            self.settings:saveSetting("download_dir", path)
            self.settings:flush()
            self:refreshSettings()
        end,
    }:chooseDir(self:downloadDir())
end

function BookOrbitStore:signOut()
    UIManager:show(ConfirmBox:new{
        text = _("Forget the server, the login and the request key? The login is shared with your other BookOrbit plugins, so they are signed out too. Downloaded books stay on the device. The API key stays valid until you revoke it in BookOrbit (Settings → You → API keys)."),
        ok_text = _("Sign out"),
        ok_callback = function()
            self.settings:delSetting("api_key")
            self.settings:flush()
            self:saveLogin{}
            self:refreshSettings()
        end,
    })
end

return BookOrbitStore
