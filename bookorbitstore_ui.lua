--[[--
The store: what each page shows and what its buttons do. The pages themselves
are drawn by bookorbitstore_widgets; every page stacks on the previous one, so
the close button (or a swipe down) always goes back one step.

Opened from the file browser, the store takes the place of the book list and
leaves whatever a launcher plugin draws around it (a status row on top, tabs at
the bottom) visible and working. Opened while reading, it uses the whole screen.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DocumentRegistry = require("document/documentregistry")
local Geom = require("ui/geometry")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local _ = require("gettext")
local N_ = _.ngettext
local T = require("ffi/util").template

local Client = require("bookorbitstore_client")
local Covers = require("bookorbitstore_covers")
local W = require("bookorbitstore_widgets")

local PAGE_SIZE = 36
local MAX_RESULTS = 30
local AUDIO = { m4b = true, mp3 = true, m4a = true, aac = true, ogg = true, opus = true, flac = true }

local STATUS = {
    pending = _("Waiting for approval"),
    approved = _("Approved"),
    rejected = _("Declined"),
    cancelled = _("Cancelled"),
    searching = _("Searching"),
    grabbed = _("Found"),
    downloading = _("Downloading"),
    importing = _("Importing"),
    needs_review = _("Needs review"),
    available = _("Available"),
    failed = _("Not found yet"),
}
local CANCELLABLE = { pending = true, approved = true, searching = true, failed = true, needs_review = true }

local function statusLabel(status) return STATUS[status] or status or "" end

local function busy(text, fn)
    local msg = InfoMessage:new{ text = text }
    UIManager:show(msg)
    UIManager:forceRePaint()
    local a, b, c = fn()
    UIManager:close(msg)
    return a, b, c
end

local function notify(text)
    UIManager:show(InfoMessage:new{ text = text })
end

local function toast(text)
    UIManager:show(Notification:new{ text = text })
end

local function authorsText(authors)
    if type(authors) ~= "table" or #authors == 0 then return nil end
    return table.concat(authors, ", ")
end

local function join(parts)
    local out = {}
    for i = 1, table.maxn(parts) do
        if parts[i] ~= nil and parts[i] ~= "" then table.insert(out, tostring(parts[i])) end
    end
    return #out > 0 and table.concat(out, " · ") or nil
end

local function seriesLine(name, index)
    if not name then return nil end
    return index and T(_("Book %1 of %2"), index, name) or name
end

local Store = {}
Store.__index = Store

function Store.new(plugin)
    local self = setmetatable({ plugin = plugin, pages = {} }, Store)
    self.covers = Covers.new(function() return self:client() end)
    return self
end

function Store:client() return self.plugin:client() end

function Store:errorText(err, errbody)
    if err == 401 or err == 403 then
        local code = type(errbody) == "table" and errbody.errorCode
        if code == "API_KEY_READ_ONLY" then
            return _("This API key is read-only. Create one with read and write access.")
        end
        return _("BookOrbit did not accept the sign-in. Check the store settings.")
    end
    if type(errbody) == "table" then
        local message = errbody.message
        if type(message) == "table" then message = table.concat(message, "\n") end
        if type(message) == "string" and message ~= "" then return message end
    end
    return T(_("Could not reach BookOrbit: %1"), tostring(err))
end

-- Runs fn when the network is up, with a busy message; on failure it shows
-- the error and on_success is not called.
function Store:call(text, fn, on_success)
    NetworkMgr:runWhenOnline(function()
        local body, err, errbody = busy(text, fn)
        if body == nil then
            notify(self:errorText(err, errbody))
            return
        end
        on_success(body)
    end)
end

-- Page stack ----------------------------------------------------------------

function Store:track(widget)
    table.insert(self.pages, widget)
end

function Store:untrack(widget)
    for i, w in ipairs(self.pages) do
        if w == widget then table.remove(self.pages, i) break end
    end
end

-- Where the store goes when it is opened from the file browser: the content
-- area of the screen it opens over, below that screen's title row (if it shows
-- one) and above whatever a launcher plugin puts at the bottom. Launchers make
-- their views, and the file browser's list, shorter to fit their bars, so this
-- follows them. nil means the whole screen.
function Store:region()
    local FileManager = require("apps/filemanager/filemanager")
    local fm = FileManager.instance
    if not fm or self.plugin.ui ~= fm then return nil end
    local own = {}
    for _i, w in ipairs(self.pages) do own[w] = true end
    local under = fm
    for i = #UIManager._window_stack, 1, -1 do
        local w = UIManager._window_stack[i].widget
        if not own[w] and (w == fm or w.covers_fullscreen) then under = w break end
    end
    -- The bottom edge: the file list ends where a launcher's bottom bar starts.
    local list = fm.file_chooser and fm.file_chooser.dimen
    if not list or not list.h or list.h <= 0 then return nil end
    local area, title_h = list, fm.title_bar and fm.title_bar:getHeight() or 0
    if under ~= fm and under.dimen and under.dimen.h then
        area = under.dimen
        title_h = (not under.no_title and under.title_bar and under.title_bar.getHeight)
            and under.title_bar:getHeight() or 0
    end
    local top = (area.y or 0) + title_h
    local bottom = math.min((area.y or 0) + area.h, (list.y or 0) + list.h)
    local region = Geom:new{ x = area.x or 0, y = top, w = area.w, h = bottom - top }
    if region.h < region.w then return nil end  -- too little room left: use the whole screen
    return region
end

-- prepare(page), if given, fills in what needs the page itself (its buttons)
-- before it is first drawn.
function Store:push(page_class, fields, prepare)
    fields.covers = self.covers
    fields.region = self:region()
    fields.on_close = function(page) self:untrack(page) end
    fields.on_left = function() self:closeAll(true) end
    local page = page_class:new(fields)
    if prepare then
        prepare(page)
        page:rebuild()
    end
    self:track(page)
    -- The whole page has to reach the screen, not just the covers on it.
    UIManager:show(page, "flashui", page.dimen, page.dimen.x, page.dimen.y)
    return page
end

-- quiet: the caller paints over the same spot right away.
function Store:closeAll(quiet)
    for i = #self.pages, 1, -1 do UIManager:close(self.pages[i], not quiet and "flashui" or nil) end
    self.pages = {}
end

-- A plain KOReader list, for the settings.
function Store:showList(title, items, subtitle)
    local store = self
    local region = self:region()
    local menu = Menu:new{
        name = "bookorbitstore_settings",
        title = title,
        subtitle = subtitle or "",
        item_table = items,
        width = region and region.w,
        height = region and region.h,
        covers_fullscreen = region == nil,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onCloseWidget = function(this)
            store:untrack(this)
            Menu.onCloseWidget(this)
        end,
    }
    if region then
        menu.on_left = function() self:closeAll(true) end
        -- Taps on the launcher's bars go to the launcher.
        menu.handleEvent = function(this, event)
            local ges = event.handler == "onGesture" and event.args and event.args[1]
            if ges and ges.pos and ges.pos:notIntersectWith(this.dimen) then return W.passDown(this, event) end
            return Menu.handleEvent(this, event)
        end
    end
    self:track(menu)
    UIManager:show(menu, "flashui", nil, region and region.x, region and region.y)
    return menu
end

-- Re-checks the ✓ marks on every open page, after a download or removal.
function Store:refreshMarks()
    for _i, page in ipairs(self.pages) do
        if page.refresh_marks then page.refresh_marks() end
        local entries = {}
        for _j, e in ipairs(page.entries or {}) do table.insert(entries, e) end
        for _j, shelf in ipairs(page.shelves or {}) do
            for _k, e in ipairs(shelf.entries) do table.insert(entries, e) end
        end
        for _j, e in ipairs(entries) do
            if e.book_id then e.check = self.plugin:onDevicePath(e.book_id) ~= nil end
        end
        if page.refresh then page:refresh() end
    end
end

-- Entries -------------------------------------------------------------------

function Store:libraryEntry(book)
    local author = authorsText(book.authors)
    return {
        title = book.title or _("Untitled"),
        subtitle = author,
        author = author,
        book_id = book.id,
        cover = book.hasCover ~= false and { book_id = book.id, updated = book.updatedAt } or nil,
        check = self.plugin:onDevicePath(book.id) ~= nil,
        callback = function() self:showBook(book.id) end,
    }
end

function Store:libraryEntries(books)
    local entries = {}
    for _i, book in ipairs(books or {}) do table.insert(entries, self:libraryEntry(book)) end
    return entries
end

function Store:deviceEntries()
    local entries = {}
    for _i, d in ipairs(self.plugin:downloads()) do
        local author = authorsText(d.authors)
        table.insert(entries, {
            title = d.title or d.path:match("[^/]+$"),
            subtitle = author,
            author = author,
            book_id = d.id,
            check = true,
            cover = d.id and { book_id = d.id, updated = d.updated } or nil,
            callback = function() self:openBook(d.path) end,
            hold_callback = function() self:onDeviceActions(d) end,
        })
    end
    return entries
end

-- Home ------------------------------------------------------------------------

function Store:showHome()
    local client = self:client()
    if not client:hasLogin() then
        UIManager:show(ConfirmBox:new{
            text = _("Sign in to your BookOrbit server to open the store."),
            ok_text = _("Sign in"),
            ok_callback = function() self.plugin:showSettings() end,
        })
        return
    end
    self:call(_("Opening the store…"), function()
        local new, err, errbody = client:books{ sort = "recently_added", order = "desc", page = 1, size = 24 }
        if not new then return nil, err, errbody end
        local recs = client:recommendations() -- optional: a new account has none
        return { new = new.items or {}, recs = recs and recs.discover or {} }
    end, function(data)
        local recs = self:libraryEntries(data.recs)
        -- Opening the store again (from a launcher tab, say) starts over at home.
        self:closeAll(true)
        local home
        home = self:push(W.HomePage, {
            title = _("Store for BookOrbit"),
            subtitle = client.base:match("^https?://([^/]+)"),
            left_icon = "appbar.settings",
            left_icon_tap_callback = function() self.plugin:showSettings() end,
            on_search = function() self:askLibrarySearch() end,
            empty_text = _("Your library is empty."),
            shelves = {
                { title = _("Recommended for you"), entries = recs,
                  on_see_all = function() self:showGrid(_("Recommended for you"), recs) end },
                { title = _("New in the library"), entries = self:libraryEntries(data.new),
                  on_see_all = function()
                      self:showBooks(_("New in the library"), { sort = "recently_added", order = "desc" })
                  end },
                { title = _("On your device"), entries = self:deviceEntries(),
                  on_see_all = function() self:showOnDevice() end },
            },
            buttons = {
                { text = _("Request a book"), callback = function() self:askRequest() end },
                { text = _("My requests"), callback = function() self:showMyRequests() end },
            },
        })
        home.refresh_marks = function() home.shelves[3].entries = self:deviceEntries() end
    end)
end

-- Library lists ----------------------------------------------------------------

function Store:showGrid(title, entries, fields)
    fields = fields or {}
    fields.title = title
    fields.entries = entries
    fields.subtitle = fields.subtitle or T(N_("1 book", "%1 books", #entries), #entries)
    return self:push(W.GridPage, fields)
end

function Store:askLibrarySearch()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Search the store"),
        fields = { { text = "", hint = _("Title, author or series") } },
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Search"), is_enter_default = true, callback = function()
                local q = util.trim(dialog:getFields()[1] or "")
                if q == "" then return end
                UIManager:close(dialog)
                self:showBooks(T(_("“%1”"), q), { q = q, sort = "title" }, q)
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- A library list one server page at a time; paging past the end fetches more.
function Store:showBooks(title, params, search_text)
    local client = self:client()
    local grid
    local function fetch(page, on_page)
        local query = { page = page, size = PAGE_SIZE }
        for k, v in pairs(params) do query[k] = v end
        self:call(_("Loading…"), function() return client:books(query) end, on_page)
    end
    fetch(1, function(body)
        local entries = self:libraryEntries(body.items)
        if #entries == 0 and search_text then
            if client:hasApiKey() then
                UIManager:show(ConfirmBox:new{
                    text = T(_("“%1” is not in your library yet. Request it?"), search_text),
                    ok_text = _("Request"),
                    ok_callback = function() self:askRequest(search_text) end,
                })
            else
                notify(_("Nothing found in your library."))
            end
            return
        end
        local next_page = 2
        grid = self:showGrid(title, entries, {
            subtitle = T(N_("1 book", "%1 books", body.total or #entries), body.total or #entries),
            has_more = body.hasNext == true,
            on_more = function()
                fetch(next_page, function(more)
                    next_page = next_page + 1
                    grid:append(self:libraryEntries(more.items), more.hasNext == true)
                end)
            end,
        })
    end)
end

function Store:showOnDevice()
    local page
    page = self:showGrid(_("On your device"), self:deviceEntries(), {
        empty_text = _("Books you download from the store show up here."),
    })
    page.refresh_marks = function()
        page.entries = self:deviceEntries()
        page.subtitle = T(N_("1 book", "%1 books", #page.entries), #page.entries)
    end
end

function Store:onDeviceActions(d)
    local dialog
    dialog = ButtonDialog:new{
        title = d.title,
        buttons = {
            { { text = _("Read now"), callback = function()
                UIManager:close(dialog)
                self:openBook(d.path)
            end } },
            { { text = _("Show in store"), callback = function()
                UIManager:close(dialog)
                self:showBook(d.id)
            end } },
            { { text = _("Remove from device"), callback = function()
                UIManager:close(dialog)
                self:removeFromDevice(d.id, d.path, d.title)
            end } },
        },
    }
    UIManager:show(dialog)
end

function Store:removeFromDevice(id, path, title)
    UIManager:show(ConfirmBox:new{
        text = T(_("Remove %1 from this device? It stays in your BookOrbit library."), title or ""),
        ok_text = _("Remove"),
        ok_callback = function()
            require("apps/filemanager/filemanager"):deleteFile(path, true)
            self.plugin:forgetDownload(id)
            self:refreshMarks()
            toast(_("Removed from this device"))
        end,
    })
end

-- Book page --------------------------------------------------------------------

function Store:localPathFor(file)
    local parts = {}
    for segment in tostring(file.devicePath or ""):gmatch("[^/\\]+") do
        if segment ~= "." and segment ~= ".." then
            table.insert(parts, util.getSafeFilename(segment, self.plugin:downloadDir()))
        end
    end
    if #parts == 0 then return nil end
    return self.plugin:downloadDir() .. "/" .. table.concat(parts, "/")
end

local function readable(file)
    return file.devicePath and DocumentRegistry:hasProvider(file.devicePath)
end

function Store:showBook(book_id)
    self:call(_("Loading…"), function() return self:client():book(book_id) end, function(book)
        local author = authorsText(book.authors)
        local related
        for _i, section in ipairs(book.relatedSections or {}) do
            if #(section.books or {}) > 0 then
                related = { title = section.title, entries = self:libraryEntries(section.books) }
                break
            end
        end
        self:push(W.BookPage, {
            book = {
                title = book.title,
                subtitle = book.subtitle,
                author = author,
                cover = book.hasCover ~= false and { book_id = book.id, updated = book.updatedAt } or nil,
                lines = {
                    seriesLine(book.seriesName, book.seriesIndex),
                    join{ book.publishedYear, book.pageCount and T(_("%1 pages"), book.pageCount), book.language },
                },
                description = book.description and util.htmlToPlainTextIfHtml(book.description),
            },
            related = related,
            on_description = function() self:showDescription(book.title, book.description) end,
        }, function(p)
            p.requested = {}
            p.refresh_marks = function() p.actions = self:bookActions(book, p) end
            p.refresh_marks()
        end)
    end)
end

function Store:showDescription(title, description)
    UIManager:show(TextViewer:new{
        title = title,
        text = util.htmlToPlainTextIfHtml(description or ""),
        show_menu = false,
    })
end

function Store:bookActions(book, page)
    local actions, readable_files, has_audio = {}, {}, false
    local local_path
    for _i, file in ipairs(book.files or {}) do
        if AUDIO[(file.format or ""):lower()] then has_audio = true end
        if readable(file) then
            local path = self:localPathFor(file)
            if path then
                table.insert(readable_files, { file = file, path = path })
                if not local_path and lfs.attributes(path, "mode") == "file" then local_path = path end
            end
        end
    end

    if local_path then
        -- Downloaded earlier, maybe by BookOrbit's own plugin.
        self.plugin:rememberDownload(book, local_path)
        table.insert(actions, { text = _("Read now"), primary = true, callback = function() self:openBook(local_path) end })
        table.insert(actions, { text = _("Remove from device"), callback = function()
            self:removeFromDevice(book.id, local_path, book.title)
        end })
    else
        for i, r in ipairs(readable_files) do
            local size = r.file.sizeBytes or r.file.sourceSizeBytes
            local format = (r.file.format or ""):upper()
            table.insert(actions, {
                text = size and T(_("Download %1 · %2"), format, util.getFriendlySize(size)) or T(_("Download %1"), format),
                primary = i == 1,
                callback = function() self:download(book, r.file, r.path) end,
            })
        end
    end
    page.book.status = #readable_files == 0 and _("Only as an audiobook in your library.") or nil

    if self:client():hasApiKey() then
        local function requestAction(kind, text)
            local status = page.requested[kind]
            if status then
                table.insert(actions, { text = status, enabled = false })
                return
            end
            table.insert(actions, { text = text, primary = #actions == 0, callback = function()
                self:submit(self:requestFromBook(book, kind), function(result)
                    page.requested[kind] = T(_("Requested: %1"), statusLabel(result.request and result.request.status))
                    page.refresh_marks()
                    page:refresh()
                end)
            end })
        end
        if #readable_files == 0 then requestAction("ebook", _("Request the ebook")) end
        if not has_audio then requestAction("audiobook", _("Request the audiobook")) end
    end
    return actions
end

function Store:requestFromBook(book, kind)
    local payload = {
        mediaKind = kind, title = book.title, authors = book.authors or {},
        subtitle = book.subtitle, seriesName = book.seriesName,
        isbn13 = book.isbn13, isbn10 = book.isbn10,
    }
    local year = tonumber(book.publishedYear)
    if year and year >= 0 and year <= 9999 then payload.publishedYear = year end
    return payload
end

function Store:download(book, file, path)
    NetworkMgr:runWhenOnline(function()
        local dir = path:match("^(.*)/[^/]+$")
        if dir and not util.makePath(dir) then
            notify(T(_("Cannot create the folder %1"), dir))
            return
        end
        local ok, err = busy(T(_("Downloading %1…"), book.title or ""), function()
            return self:client():download(file.id, path)
        end)
        if not ok then
            notify(self:errorText(err))
            return
        end
        self.plugin:rememberDownload(book, path)
        self:refreshMarks()
        toast(T(_("%1 is on your device"), book.title or ""))
    end)
end

function Store:openBook(path)
    self:closeAll(true)  -- the book covers the screen
    local ReaderUI = require("apps/reader/readerui")
    if ReaderUI.instance then
        ReaderUI.instance:switchDocument(path)
    else
        ReaderUI:showReader(path)
    end
end

-- Requests ---------------------------------------------------------------------

function Store:needApiKey()
    if self:client():hasApiKey() then return false end
    UIManager:show(ConfirmBox:new{
        text = _("Requesting books needs a BookOrbit API key with access to book requests. Add one in the store settings."),
        ok_text = _("Settings"),
        ok_callback = function() self.plugin:showSettings() end,
    })
    return true
end

function Store:askRequest(prefill)
    if self:needApiKey() then return end
    local dialog
    local function go(kind)
        local fields = dialog:getFields()
        local title, author = util.trim(fields[1] or ""), util.trim(fields[2] or "")
        if title == "" and author == "" then return end
        UIManager:close(dialog)
        self:searchWorks(title, author, kind)
    end
    dialog = MultiInputDialog:new{
        title = _("Request a book"),
        fields = {
            { text = prefill or "", hint = _("Title") },
            { text = "", hint = _("Author (optional)") },
        },
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Audiobook"), callback = function() go("audiobook") end },
            { text = _("Ebook"), is_enter_default = true, callback = function() go("ebook") end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

local function normalized(s)
    return (tostring(s or ""):lower():gsub("[%p%s]+", " "))
end

-- Several providers return the same work; keep one per title and first
-- author, preferring the one with an ISBN, then the one with a cover.
local function dedupe(candidates)
    local seen, out = {}, {}
    for _i, c in ipairs(candidates) do
        local title = c.displayTitle or c.title
        if title then
            local key = normalized(title) .. "|" .. normalized(c.authors and c.authors[1])
            local index = seen[key]
            if not index then
                if #out < MAX_RESULTS then
                    table.insert(out, c)
                    seen[key] = #out
                end
            else
                local kept = out[index]
                if (not kept.isbn13 and c.isbn13) or (not kept.coverUrl and c.coverUrl and kept.isbn13 == c.isbn13) then
                    if not c.coverUrl then c.coverUrl = kept.coverUrl end
                    out[index] = c
                elseif not kept.coverUrl and c.coverUrl then
                    kept.coverUrl = c.coverUrl
                end
            end
        end
    end
    return out
end

function Store:searchWorks(title, author, kind)
    local client = self:client()
    local params = {
        title = title ~= "" and title or nil,
        author = author ~= "" and author or nil,
        mediaKind = kind,
        resultsPerProvider = 5,
    }
    self:call(_("Searching book sources…"), function()
        local candidates, err, errbody = client:searchWorks(params)
        if not candidates then return nil, err, errbody end
        candidates = dedupe(candidates)
        local status = {}
        if #candidates > 0 then
            local query = {}
            for i, c in ipairs(candidates) do
                query[i] = {
                    title = c.displayTitle or c.title, mediaKind = kind,
                    author = c.authors and c.authors[1], isbn13 = c.isbn13,
                    providerKey = c.provider, providerId = c.providerId and tostring(c.providerId),
                }
            end
            -- The badges are a nicety; a failed check still shows the results.
            status = client:availability(query) or {}
        end
        return { candidates = candidates, status = status }
    end, function(result)
        self:showWorkResults(title ~= "" and title or author, title, author, kind, result.candidates, result.status)
    end)
end

local function workCover(c)
    if type(c.coverUrl) == "string" and c.coverUrl:match("^https?://") then return { url = c.coverUrl } end
end

function Store:showWorkResults(label, title, author, kind, candidates, statuses)
    local entries, grid = {}, nil
    for i, c in ipairs(candidates) do
        local s = statuses[i] or {}
        local by = authorsText(c.authors)
        local entry = {
            title = c.displayTitle or c.title,
            subtitle = s.existingRequestId and not s.ownedBookId and statusLabel(s.existingRequestStatus)
                or join{ by, c.publishedYear },
            author = by,
            cover = workCover(c),
            badge = s.ownedBookId and _("In library") or (s.existingRequestId and _("Requested")) or nil,
        }
        entry.callback = function() self:showWork(c, kind, s, entry, grid) end
        table.insert(entries, entry)
    end
    local footer
    if title ~= "" then
        footer = {
            text = T(_("Not listed? Request “%1” as typed"), title),
            callback = function()
                self:submit({ mediaKind = kind, title = title, authors = author ~= "" and { author } or {} })
            end,
        }
    end
    grid = self:showGrid(T(_("Request: %1"), label), entries, {
        subtitle = kind == "audiobook" and _("Audiobooks") or _("Ebooks"),
        footer_action = footer,
        empty_text = _("No books found. Check the spelling, or request it as typed below."),
    })
end

function Store:showWork(c, kind, s, entry, grid)
    local by = authorsText(c.authors)
    local page
    local function actions()
        if s.ownedBookId then
            page.book.status = _("This book is in your library.")
            return { { text = _("View in the store"), primary = true, callback = function() self:showBook(s.ownedBookId) end } }
        elseif s.existingRequestId and s.alreadySubscribed then
            page.book.status = T(_("You asked for this one: %1."), statusLabel(s.existingRequestStatus))
            return {}
        end
        local text = kind == "audiobook" and _("Request audiobook") or _("Request ebook")
        if s.existingRequestId then
            page.book.status = T(_("Someone already asked for this one: %1."), statusLabel(s.existingRequestStatus))
            text = _("Join the request")
        end
        return { { text = text, primary = true, callback = function()
            self:submit(Client.workPayload(c, kind), function(result)
                local request = result.request or {}
                s.existingRequestId, s.existingRequestStatus, s.alreadySubscribed = request.id, request.status, true
                entry.badge = _("Requested")
                entry.subtitle = statusLabel(request.status)
                page.actions = actions()
                page:refresh()
                if grid and grid.alive then grid:refresh() end
            end)
        end } }
    end
    self:push(W.BookPage, {
        book = {
            title = c.displayTitle or c.title,
            subtitle = c.subtitle,
            author = by,
            cover = workCover(c),
            lines = {
                seriesLine(c.seriesName, c.seriesIndex),
                join{ c.publishedYear, c.publisher },
                join{ c.pageCount and T(_("%1 pages"), c.pageCount), kind == "audiobook" and _("Audiobook") or _("Ebook") },
            },
            description = c.description and util.htmlToPlainTextIfHtml(c.description),
        },
        on_description = function() self:showDescription(c.displayTitle or c.title, c.description) end,
    }, function(p)
        page = p
        page.actions = actions()
    end)
end

-- on_done(result) runs after the server accepted the request.
function Store:submit(payload, on_done)
    if self:needApiKey() then return end
    self:call(_("Sending request…"), function() return self:client():submitRequest(payload) end, function(result)
        local request = result.request or {}
        toast(result.subscribed
            and T(_("Joined the request: %1"), statusLabel(request.status))
            or T(_("Requested: %1"), statusLabel(request.status)))
        if on_done then on_done(result) end
    end)
end

function Store:showMyRequests()
    if self:needApiKey() then return end
    self:call(_("Loading…"), function() return self:client():myRequests() end, function(body)
        local entries = {}
        for _i, r in ipairs(body.items or {}) do
            local by = authorsText(r.authors)
            local cover = r.matchedBookId and { book_id = r.matchedBookId, updated = r.updatedAt }
                or (type(r.coverUrl) == "string" and r.coverUrl:match("^https?://") and { url = r.coverUrl }) or nil
            table.insert(entries, {
                title = r.title,
                subtitle = join{ r.mediaKind == "audiobook" and _("Audiobook") or nil, statusLabel(r.status) },
                author = by,
                cover = cover,
                badge = r.status == "available" and _("Available") or nil,
                callback = function() self:requestActions(r) end,
            })
        end
        self:showGrid(_("My requests"), entries, {
            subtitle = T(N_("1 request", "%1 requests", body.total or #entries), body.total or #entries),
            empty_text = _("Books you request show up here, with how far along they are."),
        })
    end)
end

function Store:requestActions(r)
    local dialog
    local buttons = {}
    if r.status == "available" and r.matchedBookId then
        table.insert(buttons, { { text = _("Show in store"), callback = function()
            UIManager:close(dialog)
            self:showBook(r.matchedBookId)
        end } })
    end
    if CANCELLABLE[r.status] and not r.selfServe then
        table.insert(buttons, { { text = _("Cancel request"), callback = function()
            UIManager:close(dialog)
            self:call(_("Cancelling…"), function() return self:client():cancelRequest(r.id) end, function()
                local top = self.pages[#self.pages]
                if top then UIManager:close(top) end
                self:showMyRequests()
            end)
        end } })
    end
    table.insert(buttons, { { text = _("Close"), callback = function() UIManager:close(dialog) end } })
    local title = join{ r.title, authorsText(r.authors) } .. "\n" .. statusLabel(r.status)
    if r.decisionNote then title = title .. "\n" .. r.decisionNote end
    dialog = ButtonDialog:new{ title = title, buttons = buttons }
    UIManager:show(dialog)
end

return Store
