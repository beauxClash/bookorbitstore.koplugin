--[[--
Cover cache. Library covers come from BookOrbit (keyed by book id and its last
change, so an edited cover is fetched again); covers of books that can still
be requested come straight from the metadata provider's URL.

Files live in <KOReader>/cache/bookorbit-store/. A page shows what is cached at
once and asks for the rest with load(), which downloads them in background
processes and hands them back in a few batches.
]]

local DataStorage = require("datastorage")
local RenderImage = require("ui/renderimage")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local md5 = require("ffi/sha2").md5
local ffiUtil = require("ffi/util")
local time = require("ui/time")
local util = require("util")

local EXTENSIONS = { "jpg", "png", "gif", "webp" }
local MAX_FILES = 600
local WORKERS = 4                         -- downloads at the same time
local POLL = 0.15                         -- seconds between checks
local FIRST_PAINT = time.s(1.5)           -- wait this long for a full page of covers
local REPAINT_EVERY = time.s(1.5)         -- then paint what came, at most this often

local Covers = {}
Covers.__index = Covers

function Covers.new(client_fn)
    local dir = DataStorage:getDataDir() .. "/cache/bookorbit-store"
    util.makePath(dir)
    local self = setmetatable({ dir = dir, client_fn = client_fn, failed = {}, busy = {} }, Covers)
    self:prune()
    return self
end

-- A source is { book_id = n, updated = "..." } or { url = "https://..." }.
local function keyOf(source)
    if source.book_id then
        return "b" .. tostring(source.book_id) .. "-" .. md5(tostring(source.updated or "")):sub(1, 8)
    elseif source.url then
        return "u" .. md5(source.url)
    end
end

function Covers:cached(source)
    local key = source and keyOf(source)
    if not key then return nil end
    for _i, ext in ipairs(EXTENSIONS) do
        local path = self.dir .. "/" .. key .. "." .. ext
        if lfs.attributes(path, "mode") == "file" then return path end
    end
end

-- True while a cover is neither cached nor known to be missing.
function Covers:pending(source)
    local key = source and keyOf(source)
    return key ~= nil and not self.failed[key] and self:cached(source) == nil
end

-- KOReader picks the image decoder by file extension, so the file is named
-- after what its first bytes say it is.
local function sniff(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local head = f:read(12) or ""
    f:close()
    if head:sub(1, 3) == "\255\216\255" then return "jpg" end
    if head:sub(1, 8) == "\137PNG\r\n\26\n" then return "png" end
    if head:sub(1, 4) == "GIF8" then return "gif" end
    if head:sub(1, 4) == "RIFF" and head:sub(9, 12) == "WEBP" then return "webp" end
end

-- Blocking. Returns the cached path, or nil when there is no usable cover.
function Covers:fetch(source)
    local key = source and keyOf(source)
    if not key or self.failed[key] then return nil end
    local cached = self:cached(source)
    if cached then return cached end

    local temp = self.dir .. "/" .. key .. ".download"
    local client = self.client_fn()
    local ok
    if source.book_id then
        ok = client:thumbnail(source.book_id, temp)
    else
        ok = client:externalCover(source.url, temp)
    end
    local ext = ok and sniff(temp)
    if not ext then
        util.removeFile(temp)
        self.failed[key] = true
        return nil
    end
    local path = self.dir .. "/" .. key .. "." .. ext
    os.rename(temp, path)
    -- A file that does not decode would break the page that shows it.
    local bb = RenderImage:renderImageFile(path, false, 32, 48)
    if not bb then
        util.removeFile(path)
        self.failed[key] = true
        return nil
    end
    bb:free()
    return path
end

-- Fetches the sources in a few background processes at once, so a page of
-- covers costs about one download's wait instead of one per cover, and the
-- screen stays responsive. on_covers({ [index] = path, ... }) gets what arrived,
-- batched so e-ink refreshes stay few; on_done() runs once nothing is left.
-- is_alive() returning false stops the callbacks (downloads still finish
-- into the cache).
function Covers:load(sources, on_covers, is_alive, on_done)
    local waiting = {}   -- key -> { source, indices }
    local todo = {}
    for index, source in ipairs(sources) do
        local key = keyOf(source)
        if key and self:pending(source) then
            if not waiting[key] then
                waiting[key] = { source = source, indices = {} }
                -- A cover another page is already fetching is only waited for.
                if not self.busy[key] then table.insert(todo, source) end
            end
            table.insert(waiting[key].indices, index)
        end
    end
    if next(waiting) == nil then
        if on_done then on_done() end
        return
    end

    local jobs = {}
    for i = 1, math.min(WORKERS, #todo) do jobs[i] = {} end
    for i, source in ipairs(todo) do
        self.busy[keyOf(source)] = true
        table.insert(jobs[(i - 1) % #jobs + 1], source)
    end
    local workers = {}
    for _i, job in ipairs(jobs) do
        local pid = ffiUtil.runInSubProcess(function()
            for _j, source in ipairs(job) do self:fetch(source) end
        end)
        if pid then
            table.insert(workers, { pid = pid, job = job })
        else
            -- No fork on this device: fetch here, blocking.
            for _j, source in ipairs(job) do
                self:fetch(source)
                self.busy[keyOf(source)] = nil
            end
        end
    end

    local arrived, last_paint, started = {}, 0, UIManager:getTime()
    local function deliver()
        if next(arrived) and on_covers and is_alive() then on_covers(arrived) end
        arrived = {}
        last_paint = UIManager:getTime()
    end
    local function poll()
        for i = #workers, 1, -1 do
            if ffiUtil.isSubProcessDone(workers[i].pid) then
                for _j, source in ipairs(workers[i].job) do
                    local key = keyOf(source)
                    self.busy[key] = nil
                    if not self:cached(source) then self.failed[key] = true end
                end
                table.remove(workers, i)
            end
        end
        for key, wait in pairs(waiting) do
            local path = self:cached(wait.source)
            if path then
                for _j, index in ipairs(wait.indices) do arrived[index] = path end
                waiting[key] = nil
            elseif not self.busy[key] then
                waiting[key] = nil  -- given up on, here or by another page
            end
        end
        local now = UIManager:getTime()
        if next(waiting) == nil then
            deliver()
            if #workers == 0 then
                if on_done and is_alive() then on_done() end
                return
            end
        elseif next(arrived) and now - started >= FIRST_PAINT and now - last_paint >= REPAINT_EVERY then
            deliver()
        end
        UIManager:scheduleIn(POLL, poll)
    end
    UIManager:scheduleIn(POLL, poll)
end

-- Keeps the cache bounded: the oldest files go first.
function Covers:prune()
    local files = {}
    for name in lfs.dir(self.dir) do
        local path = self.dir .. "/" .. name
        if name:match("%.download$") then
            util.removeFile(path)  -- left over from an interrupted download
        elseif name ~= "." and name ~= ".." then
            table.insert(files, { path = path, time = lfs.attributes(path, "modification") or 0 })
        end
    end
    if #files <= MAX_FILES then return end
    table.sort(files, function(a, b) return a.time < b.time end)
    for i = 1, #files - MAX_FILES do util.removeFile(files[i].path) end
end

return Covers
