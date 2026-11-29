--- Drives the real store plugin inside the KOReader emulator against a real
-- BookOrbit server, the way a user would: menus, pages, buttons, dialogs.
-- Results go to $BOSTORE_EMU_OUT/results.txt, screenshots next to it.
local OUT = os.getenv("BOSTORE_EMU_OUT")
if not OUT then return { disabled = true } end

local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")

local Driver = WidgetContainer:extend{ name = "bookorbitstoretest", is_doc_only = false }

local SERVER = os.getenv("BOSTORE_EMU_SERVER")
local results = assert(io.open(OUT .. "/results.txt", "w"))
local failures = 0

local function report(line)
    results:write(line, "\n")
    results:flush()
    logger.info("BookOrbitStoreTest:", line)
end

local function check(name, ok, detail)
    if not ok then failures = failures + 1 end
    report((ok and "PASS  " or "FAIL  ") .. name
        .. ((not ok and detail ~= nil) and ("  -> " .. tostring(detail)) or ""))
    return ok
end

-- ─── the script runs as a coroutine, so it can wait for the UI ─────

local script

local function sleep(seconds)
    UIManager:scheduleIn(seconds, function() assert(coroutine.resume(script)) end)
    coroutine.yield()
end

local function waitFor(seconds, fn)
    local deadline = os.time() + seconds
    while true do
        local value = fn()
        if value or os.time() >= deadline then return value end
        sleep(0.25)
    end
end

local function ui()
    return require("apps/reader/readerui").instance or require("apps/filemanager/filemanager").instance
end

local function store() return ui().bookorbitstore end

local function top()
    local stack = UIManager._window_stack
    return stack[#stack] and stack[#stack].widget
end

local function textOf(widget)
    if not widget then return "" end
    return tostring(widget.text or widget.title or "")
end

local function topText() return textOf(top()) end

local shots = 0
local function shoot(name)
    UIManager:forceRePaint()
    shots = shots + 1
    local path = string.format("%s/%02d-%s.png", OUT, shots, name)
    Device.screen:shot(path)
    check("screenshot " .. name, io.open(path) ~= nil, path)
end

--- Find a button by its label anywhere in a widget tree, as a tap would.
local function findButton(widget, label, seen)
    seen = seen or {}
    if type(widget) ~= "table" or seen[widget] then return nil end
    seen[widget] = true
    if widget.text == label and type(widget.callback) == "function" and widget.onTapSelectButton then
        return widget
    end
    for k, v in pairs(widget) do
        if type(v) == "table" and k ~= "show_parent" and k ~= "parent" and k ~= "ui" and k ~= "dialog" then
            local found = findButton(v, label, seen)
            if found then return found end
        end
    end
end

local function tap(label)
    local widget = top()
    local button = findButton(widget, label)
    check("tap \"" .. label .. "\" on " .. textOf(widget):sub(1, 40):gsub("\n", " "), button ~= nil)
    if button then button.callback() end
    sleep(0.5)
end

--- The open store list (a full-screen Menu) and one of its rows.
local function list() local w = top() return w and w.item_table and w end
-- (lists are only used for the settings)

local function row(pattern)
    local menu = list()
    for _i, item in ipairs(menu and menu.item_table or {}) do
        if item.text:find(pattern) then return item end
    end
end

local function choose(pattern)
    local item = row(pattern)
    check("choose \"" .. pattern .. "\" in " .. textOf(list()), item ~= nil)
    if item then list():onMenuSelect(item) end
    sleep(0.5)
end

local function fill(...)
    local dialog = top()
    for i, value in ipairs({ ... }) do dialog.input_fields[i]:setText(value) end
end

-- A store page or the store's settings list (as opposed to a dialog on top).
local function isPage(widget)
    return widget and (widget.tiles ~= nil or widget.name == "bookorbitstore_settings")
end

local function dismiss()
    local widget = top()
    if widget and not isPage(widget) then UIManager:close(widget) end
    sleep(0.3)
end

local function back()
    local widget = top()
    if widget and not isPage(widget) and not widget.input_fields then
        UIManager:close(widget) -- a toast or message over the page
        widget = top()
    end
    if isPage(widget) then widget:onClose() end
    sleep(0.3)
end

local function tapAt(x, y)
    UIManager:sendEvent(Event:new("Gesture", { ges = "tap", pos = Geom:new{ x = x, y = y, w = 0, h = 0 },
                                               time = UIManager:getTime() }))
    sleep(0.5)
end

--- The entry the store adds to a main-menu tab, by the tab's id.
local function menuEntry(touchmenu, tab_id)
    for _i, tab in ipairs(touchmenu.tab_item_table) do
        if tab.id == tab_id then
            for _j, item in ipairs(tab) do
                if item.text == "Store for BookOrbit" then return item end
            end
        end
    end
end

-- ─── store pages ──────────────────────────────────────────────────

--- Every entry (tile) the top store page shows or holds.
local function entries(page)
    page = page or top()
    local all = {}
    for _i, e in ipairs(page and page.entries or {}) do table.insert(all, e) end
    for _i, shelf in ipairs(page and page.shelves or {}) do
        for _j, e in ipairs(shelf.entries) do table.insert(all, e) end
    end
    if page and page.related then
        for _i, e in ipairs(page.related.entries) do table.insert(all, e) end
    end
    return all
end

local function entry(pattern, page)
    for _i, e in ipairs(entries(page)) do
        if e.title and e.title:find(pattern) then return e end
    end
end

local function shelf(title)
    for _i, s in ipairs(top().shelves or {}) do
        if s.title == title then return s end
    end
end

local function open(pattern)
    local e = entry(pattern)
    check("open \"" .. pattern .. "\" on " .. tostring(top().title), e ~= nil)
    if e then e.callback() end
    sleep(0.5)
end

local function action(pattern)
    for _i, a in ipairs(top().actions or {}) do
        if a.text:find(pattern) and a.callback then return a end
    end
end

local function press(pattern)
    local a = action(pattern)
    check("press \"" .. pattern .. "\"", a ~= nil)
    if a then a.callback() end
    sleep(0.5)
end

--- Waits until every tile on the page that can have a cover has it.
local function coversLoaded(seconds)
    return waitFor(seconds or 20, function()
        for _i, tile in ipairs(top().tiles or {}) do
            if tile.entry.cover and not tile.path and top().covers:pending(tile.entry.cover) then return false end
        end
        return true
    end)
end

-- ─── scenario ─────────────────────────────────────────────────────

local function run()
    sleep(2)
    local plugin = store()
    check("plugin loaded", plugin ~= nil)

    -- No button in the menu bar; an entry under Search and under Tools.
    local menu = ui().menu
    menu:onShowMenu()
    sleep(0.5)
    local touchmenu = menu.menu_container[1]
    local extra_tab = false
    for _i, tab in ipairs(touchmenu.tab_item_table) do
        if tostring(tab.id):find("bookorbit") then extra_tab = true end
    end
    check("no store button in the menu bar", not extra_tab)
    check("the store is under Search", menuEntry(touchmenu, "search") ~= nil)
    check("the store is under Tools", menuEntry(touchmenu, "tools") ~= nil)
    local entry_item = menuEntry(touchmenu, "search")
    for i, tab in ipairs(touchmenu.tab_item_table) do
        if tab.id == "search" then touchmenu:switchMenuTab(i) end
    end
    sleep(0.3)
    shoot("search-menu")

    -- Not signed in yet: the entry asks to sign in.
    menu:onCloseFileManagerMenu()
    entry_item.callback()
    sleep(0.5)
    check("not signed in asks to sign in", topText():find("Sign in", 1, true), topText())
    tap("Sign in")

    choose("^Server and KOReader login")
    fill(SERVER, "kobo", "wrong")
    tap("Sign in")
    check("a wrong password is reported", waitFor(5, function() return topText():find("did not accept", 1, true) end), topText())
    shoot("sign-in-refused")
    dismiss()

    choose("^Server and KOReader login")
    fill(SERVER, "kobo", "kopass")
    shoot("sign-in")
    tap("Sign in")
    sleep(2.5) -- the "Signed in." message times out
    check("signed in", plugin:client():hasLogin())
    local shared = G_reader_settings:readSetting("bookorbit") or {}
    check("the login is shared with the other BookOrbit plugins", shared.username == "kobo" and shared.server_url == SERVER,
          shared.server_url)
    back()

    -- Home: search box, shelves of covers, request buttons.
    plugin:onOpenBookOrbitStore()
    sleep(0.5)
    local home = top()
    check("store home opens", home.title == "Store for BookOrbit", home.title)
    -- It takes the file list's place and leaves the file browser's title row.
    local fm = require("apps/filemanager/filemanager").instance
    local title_h = fm.title_bar:getHeight()
    check("home sits below the file browser's title row", home.dimen.y == title_h and not home.covers_fullscreen,
          home.dimen.y .. " vs " .. title_h)
    check("home fills the rest of the screen", home.dimen.y + home.dimen.h == Device.screen:getHeight(),
          home.dimen.y + home.dimen.h)
    check("new books shelf is filled", shelf("New in the library") and #shelf("New in the library").entries == 10)
    check("covers load", coversLoaded())
    sleep(0.5)
    shoot("home")

    -- A tap on the file browser's own title row still reaches it: its plus
    -- button opens the plus menu over the store.
    tapAt(Device.screen:getWidth() - Device.screen:scaleBySize(20), math.floor(title_h / 2))
    check("taps outside the store reach the file browser", top() ~= home and not isPage(top()), textOf(top()))
    shoot("file-browser-tap")
    dismiss()
    check("the store is still there", top() == home)

    shelf("New in the library").on_see_all()
    sleep(0.5)
    check("see all shows a grid", top().entries and #top().entries == 10, top().title)
    check("grid covers load", coversLoaded())
    shoot("grid")
    top():onNextPage()
    sleep(0.5)
    check("the grid pages", top().page == 2)
    coversLoaded()
    shoot("grid-page-2")
    back()

    -- A book page; download it.
    open("^The Quiet Lighthouse")
    local book = top()
    check("book page opens", book.book and book.book.title == "The Quiet Lighthouse")
    check("book page shows more by the author", book.related and #book.related.entries > 0,
          book.related and book.related.title)
    coversLoaded()
    shoot("book-page")
    press("^Download EPUB")
    check("download turns the button into Read now", waitFor(10, function() return action("^Read now") ~= nil end))
    shoot("book-downloaded")
    back()
    check("home marks it as on the device", entry("^The Quiet Lighthouse").check == true)
    check("home has an On your device shelf", shelf("On your device") and #shelf("On your device").entries == 1)
    coversLoaded()
    shoot("home-after-download")

    -- Search the library.
    home.on_search()
    sleep(0.5)
    fill("Mara Lind")
    tap("Search")
    check("search lists the author's books", top().entries and #top().entries == 3, top().entries and #top().entries)
    coversLoaded()
    shoot("search-results")
    back()

    -- Requests need linking first.
    tap("Request a book")
    check("requests need linking first", topText():find("API key", 1, true), topText())
    dismiss()

    home.left_icon_tap_callback()
    sleep(0.5)
    choose("^Book requests")
    fill("reader", "Testpass123")
    tap("Link")
    sleep(2.5)
    check("requests linked", plugin:client():hasApiKey())
    shoot("settings-linked")
    back()

    tap("Request a book")
    fill("Down and Out in the Magic Kingdom", "Cory Doctorow")
    shoot("request-form")
    tap("Ebook")
    check("request search shows results", waitFor(90, function()
        return top().entries and tostring(top().title):find("^Request:") and #top().entries > 0
    end), topText())
    local result_page = top()
    coversLoaded(40)
    shoot("request-results")
    -- The client test already asked for the top result, which shows its status.
    local asked, fresh
    for _i, e in ipairs(result_page.entries) do
        if e.badge then asked = asked or e elseif not fresh then fresh = e end
    end
    check("a result asked for before shows its status", asked ~= nil)
    check("a result not asked for yet", fresh ~= nil)
    fresh.callback()
    sleep(0.5)
    check("result page offers the request", action("^Request ebook") ~= nil)
    coversLoaded(20)
    shoot("request-page")
    local request_page = top()
    press("^Request ebook")
    check("the page shows the request", waitFor(10, function()
        return request_page.book.status and request_page.book.status:find("asked for", 1, true)
    end), request_page.book.status)
    shoot("request-sent")
    back()
    check("the result now has a badge", fresh.badge ~= nil, fresh.badge)
    shoot("request-results-marked")
    back()

    tap("My requests")
    check("my requests lists them", top().entries and #top().entries >= 2)
    coversLoaded(20)
    shoot("my-requests")
    back()

    -- A library book offers the missing audiobook.
    open("^Orbit of Small Things")
    check("library book offers the audiobook", action("^Request the audiobook") ~= nil)
    shoot("book-page-request-audiobook")
    back()

    shelf("On your device").on_see_all()
    sleep(0.5)
    check("on your device lists the download", entry("^The Quiet Lighthouse") ~= nil)
    shoot("on-your-device")
    open("^The Quiet Lighthouse")
    check("the book opens in the reader", waitFor(10, function()
        local r = require("apps/reader/readerui").instance
        return r and r.document and r.document.file:find("Quiet Lighthouse", 1, true)
    end))
    check("the store pages are closed", #plugin.store.pages == 0, #plugin.store.pages)
    sleep(1)
    shoot("reading")

    -- From the reader the store opens over the whole screen.
    plugin = store()
    plugin:onOpenBookOrbitStore()
    sleep(0.5)
    check("store opens from the reader", top().title == "Store for BookOrbit", top().title)
    check("from the reader it covers the whole screen", top().covers_fullscreen == true)
    coversLoaded()
    shoot("reader-store")
    back()

    report(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
    results:close()
    UIManager:quit()
end

function Driver:init()
    if UIManager._bostore_test_started then return end
    UIManager._bostore_test_started = true
    script = coroutine.create(function()
        local ok, err = xpcall(run, debug.traceback)
        if not ok then
            check("scenario ran to the end", false, err)
            report(failures .. " FAILED (in emulator)")
            results:close()
            UIManager:quit()
        end
    end)
    UIManager:scheduleIn(1, function() assert(coroutine.resume(script)) end)
end

return Driver
