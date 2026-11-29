--[[--
Store widgets, drawn for e-ink: black on white, outlined buttons, pages
instead of scrolling.

  Tile      a cover with title and author under it, and an optional badge
  Shelf     a titled row of tiles with "See all"; swipe it for more
  Page      a page with a title bar (the file list area or the whole screen); the base of the three below
  GridPage  a paged grid of tiles (See all, search results, requests)
  HomePage  search box, shelves, request buttons
  BookPage  big cover, title, buttons, description, "more like this"

Entries are plain tables: { title, subtitle, cover = source (see covers),
badge, check, callback, hold_callback }.
]]

local Blitbuffer = require("ffi/blitbuffer")
local BottomContainer = require("ui/widget/container/bottomcontainer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconWidget = require("ui/widget/iconwidget")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local OverlapGroup = require("ui/widget/overlapgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local _ = require("gettext")
local T = require("ffi/util").template

local Screen = Device.screen
local function S(n) return Screen:scaleBySize(n) end

local MARGIN = S(14)
local GAP = S(10)
local COVER_RATIO = 1.5

local FACE = {
    section = Font:getFace("smallinfofontbold", 18),
    tile_title = Font:getFace("smallinfofontbold", 14),
    tile_sub = Font:getFace("xx_smallinfofont", 13),
    badge = Font:getFace("smallinfofontbold", 12),
    placeholder_title = Font:getFace("smallinfofontbold", 14),
    placeholder_sub = Font:getFace("xx_smallinfofont", 12),
    book_title = Font:getFace("tfont", 22),
    book_sub = Font:getFace("cfont", 17),
    book_meta = Font:getFace("cfont", 15),
    body = Font:getFace("cfont", 16),
    search = Font:getFace("cfont", 18),
    empty = Font:getFace("cfont", 18),
}

local W = {}

-- Line height as TextBoxWidget measures it, so text blocks can be sized in lines.
local function lineHeight(face) return math.floor(1.3 * face.size + 0.5) end

local function tappable(child, on_tap, on_hold)
    local box = InputContainer:new{ child }
    box.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = function() return box.dimen end } },
        Hold = { GestureRange:new{ ges = "hold", range = function() return box.dimen end } },
    }
    function box:onTap() if on_tap then on_tap() end return true end
    function box:onHold() if on_hold then on_hold() end return true end
    return box
end
W.tappable = tappable

-- Covers -----------------------------------------------------------------------

local function placeholder(entry, w, h)
    local inner = w - 2 * S(6)
    local group = VerticalGroup:new{ align = "center",
        TextBoxWidget:new{
            text = entry.title or "", face = FACE.placeholder_title, width = inner, alignment = "center",
            height = 4 * lineHeight(FACE.placeholder_title), height_adjust = true, height_overflow_show_ellipsis = true,
        },
    }
    if entry.author then
        table.insert(group, VerticalSpan:new{ width = S(6) })
        table.insert(group, TextBoxWidget:new{
            text = entry.author, face = FACE.placeholder_sub, width = inner, alignment = "center",
            height = 2 * lineHeight(FACE.placeholder_sub), height_adjust = true, height_overflow_show_ellipsis = true,
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        })
    end
    return FrameContainer:new{
        width = w, height = h, margin = 0, padding = 0, bordersize = Size.border.thin,
        background = Blitbuffer.COLOR_WHITE,
        CenterContainer:new{ dimen = Geom:new{ w = w - 2 * Size.border.thin, h = h - 2 * Size.border.thin }, group },
    }
end

local function badge(text, w)
    return FrameContainer:new{
        width = w, margin = 0, bordersize = 0, padding = S(3), background = Blitbuffer.COLOR_BLACK,
        CenterContainer:new{
            dimen = Geom:new{ w = w - 2 * S(3), h = lineHeight(FACE.badge) },
            TextWidget:new{ text = text, face = FACE.badge, fgcolor = Blitbuffer.COLOR_WHITE, max_width = w - 2 * S(3) },
        },
    }
end

local function checkmark()
    local size = S(26)
    return FrameContainer:new{
        width = size, height = size, margin = 0, padding = 0, bordersize = Size.border.thin,
        radius = math.floor(size / 2), background = Blitbuffer.COLOR_BLACK, color = Blitbuffer.COLOR_WHITE,
        CenterContainer:new{
            dimen = Geom:new{ w = size - 2 * Size.border.thin, h = size - 2 * Size.border.thin },
            TextWidget:new{ text = "✓", face = FACE.badge, fgcolor = Blitbuffer.COLOR_WHITE },
        },
    }
end

-- The cover itself, framed tightly: the image scaled to fit w x h, or a
-- printed title in a 2:3 box while there is no image.
local function coverBox(entry, w, h, path)
    local border = Size.border.thin
    if path then
        local max_w, max_h = w - 2 * border, h - 2 * border
        local probe = ImageWidget:new{ file = path, width = max_w, height = max_h, scale_factor = 0 }
        local ok = pcall(probe._render, probe)
        local iw, ih = max_w, max_h
        if ok and probe._bb then iw, ih = probe._bb:getWidth(), probe._bb:getHeight() end
        probe:free()
        if ok then
            return FrameContainer:new{
                margin = 0, padding = 0, bordersize = border, background = Blitbuffer.COLOR_WHITE,
                ImageWidget:new{ file = path, width = iw, height = ih, scale_factor = 0 },
            }
        end
    end
    local pw = math.min(w, math.floor(h / COVER_RATIO))
    return placeholder(entry, pw, math.min(h, math.floor(pw * COVER_RATIO)))
end

-- A cover standing at the bottom of a w x h slot, like a book on a shelf
-- (or hanging from the top, with at_top), with its badge or check mark on it.
function W.cover(entry, w, h, path, at_top)
    local box = coverBox(entry, w, h, path)
    if entry.badge or entry.check then
        local size = box:getSize()
        local group = OverlapGroup:new{ dimen = Geom:new{ w = size.w, h = size.h }, box }
        if entry.badge then
            local b = badge(entry.badge, size.w)
            b.overlap_offset = { 0, size.h - b:getSize().h }
            table.insert(group, b)
        end
        if entry.check then
            local c = checkmark()
            c.overlap_offset = { size.w - c:getSize().w - S(5), S(5) }
            table.insert(group, c)
        end
        box = group
    end
    if at_top then
        return LeftContainer:new{ dimen = Geom:new{ w = w, h = box:getSize().h }, box }
    end
    return BottomContainer:new{ dimen = Geom:new{ w = w, h = h }, box }
end

-- Tile ---------------------------------------------------------------------------

local Tile = InputContainer:extend{
    entry = nil,
    width = nil,
    cover_h = nil,
    path = nil,
}

function Tile.textHeight()
    return S(4) + lineHeight(FACE.tile_title) + lineHeight(FACE.tile_sub)
end

function Tile:init()
    self.dimen = Geom:new{ w = self.width, h = self.cover_h + Tile.textHeight() }
    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } },
        Hold = { GestureRange:new{ ges = "hold", range = function() return self.dimen end } },
    }
    self:build()
end

function Tile:build()
    local e = self.entry
    self[1] = VerticalGroup:new{ align = "center",
        W.cover(e, self.width, self.cover_h, self.path),
        VerticalSpan:new{ width = S(4) },
        TextWidget:new{ text = e.title or "", face = FACE.tile_title, max_width = self.width },
        TextWidget:new{ text = e.subtitle or "", face = FACE.tile_sub, max_width = self.width,
                        fgcolor = Blitbuffer.COLOR_DARK_GRAY },
    }
end

function Tile:setCover(path)
    self.path = path
    self:build()
end

function Tile:onTap()
    if self.entry.callback then self.entry.callback() end
    return true
end

function Tile:onHold()
    if self.entry.hold_callback then self.entry.hold_callback() end
    return true
end

W.Tile = Tile

-- Remembers the covers of entries from..to for loading ahead.
local function prefetchEntries(page, entries, from, to)
    for i = from, math.min(to, #entries) do
        if entries[i].cover then table.insert(page.prefetch, entries[i].cover) end
    end
end

-- Row of tiles, left-aligned, each `tile_w` wide.
local function tileRow(page, entries, from, count, tile_w, cover_h, tiles)
    local row = HorizontalGroup:new{ align = "top" }
    for i = from, from + count - 1 do
        local entry = entries[i]
        if not entry then break end
        if i > from then table.insert(row, HorizontalSpan:new{ width = GAP }) end
        local tile = Tile:new{ entry = entry, width = tile_w, cover_h = cover_h, path = page:coverPath(entry) }
        table.insert(tiles, tile)
        table.insert(row, tile)
    end
    return row
end

local function sectionHeader(text, width, link_text, link_callback, show_parent)
    local title = TextWidget:new{ text = text, face = FACE.section, max_width = width - S(120) }
    local h = math.max(title:getSize().h, S(40))
    local group = OverlapGroup:new{ dimen = Geom:new{ w = width, h = h },
        LeftContainer:new{ dimen = Geom:new{ w = width, h = h }, title },
    }
    if link_text then
        local link = Button:new{
            text = link_text, bordersize = 0, padding = S(4), text_font_size = 16, text_font_bold = false,
            callback = link_callback, show_parent = show_parent,
        }
        local right = RightContainer:new{ dimen = Geom:new{ w = link:getSize().w, h = h }, link }
        right.overlap_align = "right"
        table.insert(group, right)
    end
    return group
end

-- Page ---------------------------------------------------------------------------

-- Sends an event to the window right under `widget`. A launcher tab tapped
-- that way usually brings up another screen; then `widget.on_left` runs, so
-- the store can close instead of lingering under it.
function W.passDown(widget, event)
    local stack = UIManager._window_stack
    for i = #stack, 2, -1 do
        if stack[i].widget == widget then
            local handled = stack[i - 1].widget:handleEvent(event)
            UIManager:nextTick(function()
                local top = UIManager._window_stack[#UIManager._window_stack]
                if widget.on_left and top and top.widget ~= widget and top.widget.covers_fullscreen then
                    widget.on_left()
                end
            end)
            return handled
        end
    end
    return false
end

local Page = InputContainer:extend{
    title = "",
    subtitle = nil,
    left_icon = nil,
    left_icon_tap_callback = nil,
    covers = nil,          -- the Covers cache
    region = nil,          -- where on screen the page goes (default: all of it)
    on_close = nil,
    on_left = nil,         -- a tap on a launcher bar brought up another screen
}

function Page:init()
    local r = self.region
    self.dimen = r and Geom:new{ x = r.x, y = r.y, w = r.w, h = r.h }
        or Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.covers_fullscreen = self.dimen.w >= Screen:getWidth() and self.dimen.h >= Screen:getHeight()
    -- Covers look much better dithered on e-ink.
    self.dithered = true
    self.alive = true
    self.generation = 0
    self.ges_events = {
        Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
    }
    if Device:hasKeys() then
        local Input = Device.input
        self.key_events = {
            Close = { { Input.group.Back } },
            NextPage = { { Input.group.PgFwd } },
            PrevPage = { { Input.group.PgBack } },
        }
    end
    self:rebuild()
end

-- A page that leaves room for a launcher's bars hands taps on them to the
-- screen underneath, so those bars keep working while the store is open.
function Page:handleEvent(event)
    local ges = event.handler == "onGesture" and event.args and event.args[1]
    if ges and ges.pos and not self.covers_fullscreen and ges.pos:notIntersectWith(self.dimen) then
        return W.passDown(self, event)
    end
    return InputContainer.handleEvent(self, event)
end

function Page:coverPath(entry)
    return entry.cover and self.covers:cached(entry.cover)
end

function Page:rebuild()
    self.generation = self.generation + 1
    self.tiles = {}
    self.prefetch = {}
    local w, h = self.dimen.w, self.dimen.h
    self.title_bar = TitleBar:new{
        width = w, fullscreen = true, align = "center",
        title = self.title, subtitle = self.subtitle,
        with_bottom_line = true, bottom_line_color = Blitbuffer.COLOR_DARK_GRAY,
        left_icon = self.left_icon, left_icon_tap_callback = self.left_icon_tap_callback,
        close_callback = function() self:onClose() end,
        show_parent = self,
    }
    local body_h = h - self.title_bar:getHeight()
    self[1] = FrameContainer:new{
        width = w, height = h, margin = 0, padding = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{ align = "left",
            self.title_bar,
            self:buildBody(w, body_h) or VerticalSpan:new{ width = 0 },
        },
    }
    self:loadCovers()
end

function Page:buildBody() end

function Page:refresh()
    self:rebuild()
    UIManager:setDirty(self, "ui")
end

-- Asks for the covers of every tile on screen that has none yet and paints
-- them in a few batches as they arrive; then warms the cache with the covers
-- the next swipe or page will need, without painting.
function Page:loadCovers()
    local tiles, sources = {}, {}
    for _i, tile in ipairs(self.tiles) do
        if not tile.path and tile.entry.cover then
            table.insert(tiles, tile)
            table.insert(sources, tile.entry.cover)
        end
    end
    local prefetch = self.prefetch
    local generation = self.generation
    local function alive() return self.alive and self.generation == generation end
    self.covers:load(sources, function(arrived)
        local region
        for i, path in pairs(arrived) do
            local tile = tiles[i]
            tile:setCover(path)
            region = region and region:combine(tile.dimen) or tile.dimen:copy()
        end
        UIManager:setDirty(self, function() return "ui", region, true end)
    end, alive, function()
        self.covers:load(prefetch, nil, alive)
    end)
end

function Page:onClose()
    UIManager:close(self, "flashui", self.dimen)
    return true
end

function Page:onCloseWidget()
    self.alive = false
    if self.on_close then self.on_close(self) end
end

function Page:onSwipe(_arg, ges)
    local direction = ges.direction
    if direction == "west" then return self:onNextPage()
    elseif direction == "east" then return self:onPrevPage()
    elseif direction == "south" then return self:onClose()
    end
end

function Page:onNextPage() return false end
function Page:onPrevPage() return false end

W.Page = Page

-- GridPage -----------------------------------------------------------------------

local GridPage = Page:extend{
    entries = nil,
    has_more = false,
    on_more = nil,        -- function(): fetch more entries, then call :append()
    footer_action = nil,  -- { text, callback }
    empty_text = nil,
    page = 1,
}

function GridPage:layout()
    local landscape = self.dimen.w > self.dimen.h
    return landscape and 5 or 3, landscape and 2 or 3
end

function GridPage:perPage()
    local cols, rows = self:layout()
    return cols * rows
end

function GridPage:pageCount()
    return math.max(1, math.ceil(#self.entries / self:perPage()))
end

function GridPage:buildBody(w, h)
    local cols, rows = self:layout()
    local body = VerticalGroup:new{ align = "center" }

    -- Footer: an optional action, then page navigation.
    local footer = VerticalGroup:new{ align = "center" }
    if self.footer_action then
        table.insert(footer, Button:new{
            text = self.footer_action.text, width = w - 2 * MARGIN, radius = S(6),
            bordersize = Size.border.thin, text_font_size = 16, text_font_bold = false,
            callback = self.footer_action.callback, show_parent = self,
        })
        table.insert(footer, VerticalSpan:new{ width = S(6) })
    end
    local pages = self:pageCount()
    local nav = HorizontalGroup:new{ align = "center",
        Button:new{ icon = "chevron.left", bordersize = 0, enabled = self.page > 1,
                    callback = function() self:onPrevPage() end, show_parent = self },
        HorizontalSpan:new{ width = S(24) },
        TextWidget:new{ text = T(_("%1 of %2"), self.page, pages .. (self.has_more and "+" or "")), face = FACE.tile_sub },
        HorizontalSpan:new{ width = S(24) },
        Button:new{ icon = "chevron.right", bordersize = 0, enabled = self.page < pages or self.has_more,
                    callback = function() self:onNextPage() end, show_parent = self },
    }
    if pages > 1 or self.has_more then table.insert(footer, nav) end
    local footer_h = footer:getSize().h + S(6)

    if #self.entries == 0 then
        table.insert(body, CenterContainer:new{
            dimen = Geom:new{ w = w, h = h - footer_h },
            TextBoxWidget:new{ text = self.empty_text or _("Nothing here yet."), face = FACE.empty,
                               width = w - 4 * MARGIN, alignment = "center" },
        })
        table.insert(body, footer)
        return body
    end

    local grid_h = h - footer_h - 2 * GAP
    local tile_w = math.floor((w - 2 * MARGIN - (cols - 1) * GAP) / cols)
    local cover_h = math.min(math.floor(tile_w * COVER_RATIO),
        math.floor((grid_h - rows * (Tile.textHeight() + GAP)) / rows))
    local grid = VerticalGroup:new{ align = "left" }
    local first = (self.page - 1) * cols * rows + 1
    prefetchEntries(self, self.entries, first + cols * rows, first + 2 * cols * rows - 1)
    for r = 0, rows - 1 do
        local row = tileRow(self, self.entries, first + r * cols, cols, tile_w, cover_h, self.tiles)
        if #row > 0 then
            table.insert(grid, VerticalSpan:new{ width = GAP })
            table.insert(grid, row)
        end
    end
    -- Rows start at the top, however few there are.
    table.insert(body, HorizontalGroup:new{ align = "top",
        HorizontalSpan:new{ width = MARGIN },
        grid,
        HorizontalSpan:new{ width = w - 2 * MARGIN - grid:getSize().w },
    })
    table.insert(body, VerticalSpan:new{ width = grid_h + 2 * GAP - grid:getSize().h })
    table.insert(body, footer)
    return body
end

function GridPage:onNextPage()
    if self.page < self:pageCount() then
        self.page = self.page + 1
        self:refresh()
    elseif self.has_more and self.on_more then
        self.on_more()
    end
    return true
end

function GridPage:onPrevPage()
    if self.page > 1 then
        self.page = self.page - 1
        self:refresh()
    end
    return true
end

-- More entries arrived (the next server page): show the first of them.
function GridPage:append(entries, has_more, subtitle)
    local before = #self.entries
    for _i, e in ipairs(entries) do table.insert(self.entries, e) end
    self.has_more = has_more
    if subtitle then self.subtitle = subtitle end
    if #self.entries > before then self.page = math.floor(before / self:perPage()) + 1 end
    self:refresh()
end

W.GridPage = GridPage

-- Shelf --------------------------------------------------------------------------

-- A titled row; swiping left or right on it shows the next or previous tiles.
local Shelf = InputContainer:extend{
    page = nil,            -- the Page it is on
    title = "",
    entries = nil,
    per_row = 4,
    width = nil,
    cover_h = nil,
    on_see_all = nil,
}

function Shelf.height(cover_h)
    return S(40) + S(4) + cover_h + Tile.textHeight()
end

function Shelf:init()
    self.offset = self.offset or 0
    self.dimen = Geom:new{ w = self.width, h = Shelf.height(self.cover_h) }
    self.ges_events = {
        Swipe = { GestureRange:new{ ges = "swipe", range = function() return self.dimen end } },
    }
    self:build()
end

function Shelf:tileWidth()
    return math.floor((self.width - (self.per_row - 1) * GAP) / self.per_row)
end

function Shelf:build()
    local tiles = {}
    self[1] = VerticalGroup:new{ align = "left",
        sectionHeader(self.title, self.width, self.on_see_all and _("See all ›"), self.on_see_all, self.page),
        VerticalSpan:new{ width = S(4) },
        tileRow(self.page, self.entries, self.offset + 1, self.per_row, self:tileWidth(), self.cover_h, tiles),
    }
    for _i, tile in ipairs(tiles) do table.insert(self.page.tiles, tile) end
    prefetchEntries(self.page, self.entries, self.offset + self.per_row + 1, self.offset + 2 * self.per_row)
end

function Shelf:onSwipe(_arg, ges)
    local step
    if ges.direction == "west" and self.offset + self.per_row < #self.entries then step = self.per_row
    elseif ges.direction == "east" and self.offset > 0 then step = -self.per_row end
    if not step then return false end
    self.offset = self.offset + step
    -- Remember the position, so a page refresh keeps it.
    self.page.shelf_offsets[self.title] = self.offset
    self.page:refresh()
    return true
end

W.Shelf = Shelf

-- HomePage -----------------------------------------------------------------------

local HomePage = Page:extend{
    shelves = nil,     -- { { title, entries, on_see_all } }
    on_search = nil,
    buttons = nil,     -- { { text, callback } }
    empty_text = nil,
}

function HomePage:init()
    self.shelf_offsets = {}
    Page.init(self)
end

function HomePage:buildBody(w, h)
    local inner_w = w - 2 * MARGIN
    local body = VerticalGroup:new{ align = "left" }

    local search = FrameContainer:new{
        width = inner_w, margin = 0, padding = S(10), bordersize = Size.border.thin, radius = S(8),
        HorizontalGroup:new{ align = "center",
            IconWidget:new{ icon = "appbar.search", width = S(26), height = S(26) },
            HorizontalSpan:new{ width = S(10) },
            TextWidget:new{ text = _("Search the store"), face = FACE.search, fgcolor = Blitbuffer.COLOR_DARK_GRAY },
        },
    }
    table.insert(body, VerticalSpan:new{ width = GAP })
    table.insert(body, tappable(search, self.on_search))

    local buttons = HorizontalGroup:new{ align = "center" }
    local button_w = math.floor((inner_w - GAP * (#self.buttons - 1)) / #self.buttons)
    for i, b in ipairs(self.buttons) do
        if i > 1 then table.insert(buttons, HorizontalSpan:new{ width = GAP }) end
        table.insert(buttons, Button:new{
            text = b.text, width = button_w, radius = S(6), bordersize = Size.border.thin,
            text_font_size = 17, callback = b.callback, show_parent = self,
        })
    end
    local buttons_h = buttons:getSize().h

    local shelves = {}
    for _i, s in ipairs(self.shelves) do
        if #s.entries > 0 then table.insert(shelves, s) end
    end
    local landscape = w > h
    local per_row = landscape and 6 or 4
    local tile_w = math.floor((inner_w - (per_row - 1) * GAP) / per_row)
    local avail = h - search:getSize().h - buttons_h - 4 * GAP
    -- Show as many shelves as fit with readable covers.
    local cover_h
    while #shelves > 0 do
        local fixed = Shelf.height(0) + GAP
        cover_h = math.min(math.floor(tile_w * COVER_RATIO), math.floor(avail / #shelves - fixed))
        if cover_h >= tile_w then break end
        table.remove(shelves)
    end

    local middle = VerticalGroup:new{ align = "left" }
    for _i, s in ipairs(shelves) do
        table.insert(middle, VerticalSpan:new{ width = GAP })
        table.insert(middle, Shelf:new{
            page = self, title = s.title, entries = s.entries, per_row = per_row, width = inner_w,
            cover_h = cover_h, on_see_all = s.on_see_all, offset = self.shelf_offsets[s.title],
        })
    end
    if #shelves == 0 then
        table.insert(middle, CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = avail },
            TextBoxWidget:new{ text = self.empty_text or "", face = FACE.empty, width = inner_w, alignment = "center" },
        })
    end
    table.insert(body, LeftContainer:new{ dimen = Geom:new{ w = inner_w, h = avail + GAP }, middle })
    table.insert(body, VerticalSpan:new{ width = GAP })
    table.insert(body, buttons)
    return CenterContainer:new{ dimen = Geom:new{ w = w, h = h }, body }
end

W.HomePage = HomePage

-- BookPage -----------------------------------------------------------------------

local BookPage = Page:extend{
    book = nil,     -- { title, subtitle, author, lines = {...}, description, cover, status }
    actions = nil,  -- { { text, callback, primary } }
    related = nil,  -- { title, entries }
    on_description = nil,
}

function BookPage:buildBody(w, h)
    local b = self.book
    local inner_w = w - 2 * MARGIN
    local cover_w = math.floor(inner_w * 0.38)
    local cover_h = math.floor(cover_w * COVER_RATIO)
    local info_w = inner_w - cover_w - 2 * GAP

    local info = VerticalGroup:new{ align = "left" }
    local function add(widget, space)
        if #info > 0 then table.insert(info, VerticalSpan:new{ width = space or S(6) }) end
        table.insert(info, widget)
    end
    add(TextBoxWidget:new{ text = b.title or "", face = FACE.book_title, width = info_w,
                           height = 3 * lineHeight(FACE.book_title), height_adjust = true,
                           height_overflow_show_ellipsis = true })
    if b.subtitle then
        add(TextBoxWidget:new{ text = b.subtitle, face = FACE.book_sub, width = info_w,
                               height = 2 * lineHeight(FACE.book_sub), height_adjust = true,
                               height_overflow_show_ellipsis = true }, S(2))
    end
    if b.author then add(TextWidget:new{ text = b.author, face = FACE.book_sub, max_width = info_w }) end
    for _i, line in ipairs(b.lines or {}) do
        add(TextWidget:new{ text = line, face = FACE.book_meta, max_width = info_w, fgcolor = Blitbuffer.COLOR_DARK_GRAY }, S(3))
    end
    if b.status then
        add(TextBoxWidget:new{ text = b.status, face = FACE.tile_title, width = info_w }, S(10))
    end
    for i, action in ipairs(self.actions or {}) do
        add(Button:new{
            text = action.text, width = info_w, radius = S(6), enabled = action.enabled ~= false,
            bordersize = action.primary and S(3) or Size.border.thin,
            text_font_size = action.primary and 18 or 16, text_font_bold = action.primary == true,
            callback = action.callback, show_parent = self,
        }, i == 1 and S(14) or S(8))
    end

    local top_h = math.max(cover_h, info:getSize().h)
    local top = HorizontalGroup:new{ align = "top",
        W.cover({ title = b.title, author = b.author }, cover_w, cover_h, b.cover and self.covers:cached(b.cover), true),
        HorizontalSpan:new{ width = 2 * GAP },
        info,
    }
    if b.cover and not self.covers:cached(b.cover) then
        -- The big cover loads like a tile.
        self.tiles = self.tiles or {}
        local holder = { entry = { cover = b.cover }, path = nil }
        function holder.setCover(_self, path)
            top[1] = W.cover({ title = b.title, author = b.author }, cover_w, cover_h, path, true)
            top:resetLayout()
            holder.path = path
        end
        table.insert(self.tiles, holder)
    end

    local body = VerticalGroup:new{ align = "left",
        VerticalSpan:new{ width = GAP },
        top,
    }
    local used = GAP + top_h

    local related_h = 0
    local related_shelf
    if self.related and #self.related.entries > 0 then
        local per_row = w > h and 6 or 4
        local tile_w = math.floor((inner_w - (per_row - 1) * GAP) / per_row)
        -- Shorter covers when room is tight (a launcher's bars take some), but
        -- never squatter than square, and leave a few lines for the description.
        local room = h - used - 5 * GAP - S(8) - Shelf.height(0) - 3 * lineHeight(FACE.body)
        local rc_h = math.min(math.floor(tile_w * COVER_RATIO), room)
        related_h = Shelf.height(rc_h) + 2 * GAP
        if rc_h >= tile_w then
            related_shelf = Shelf:new{
                page = self, title = self.related.title, entries = self.related.entries,
                per_row = per_row, width = inner_w, cover_h = rc_h,
                offset = self.shelf_offsets and self.shelf_offsets[self.related.title],
            }
        else
            related_h = 0
        end
    end

    local desc_h = h - used - related_h - 2 * GAP
    if b.description and b.description ~= "" and desc_h > 2 * lineHeight(FACE.body) then
        local lines = math.floor((desc_h - S(8)) / lineHeight(FACE.body))
        table.insert(body, VerticalSpan:new{ width = GAP })
        table.insert(body, LineWidget:new{ dimen = Geom:new{ w = inner_w, h = Size.line.thin },
                                           background = Blitbuffer.COLOR_GRAY })
        table.insert(body, VerticalSpan:new{ width = S(8) })
        table.insert(body, tappable(TextBoxWidget:new{
            text = b.description, face = FACE.body, width = inner_w,
            height = lines * lineHeight(FACE.body), height_overflow_show_ellipsis = true,
        }, self.on_description))
    end
    local filler = h - body:getSize().h - related_h
    if filler > 0 then table.insert(body, VerticalSpan:new{ width = filler }) end
    if related_shelf then
        table.insert(body, VerticalSpan:new{ width = GAP })
        table.insert(body, related_shelf)
    end
    -- Measuring above cached the layout; it has grown since.
    body:resetLayout()
    return CenterContainer:new{ dimen = Geom:new{ w = w, h = h },
        LeftContainer:new{ dimen = Geom:new{ w = inner_w, h = h }, body } }
end

function BookPage:init()
    self.shelf_offsets = {}
    Page.init(self)
end

W.BookPage = BookPage

return W
