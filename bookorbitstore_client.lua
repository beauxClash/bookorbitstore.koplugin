--[[--
HTTP client for the BookOrbit server.

Two credentials, because BookOrbit has two auth systems:
  * the KOReader login (username + MD5 of the KOReader password, sent as
    x-auth-user / x-auth-key) opens /api/v1/koreader/plugin/catalog/*:
    browsing, recommendations and downloads, exactly as the official
    BookOrbit plugin uses it;
  * a BookOrbit API key (Authorization: Bearer bok_...) opens the ordinary
    /api/v1 routes, which is where book requests and the metadata search
    behind them live. The KOReader login cannot reach those.
]]

local http = require("socket.http")
local lfs = require("libs/libkoreader-lfs")
local ltn12 = require("ltn12")
local rapidjson = require("rapidjson")
local socket = require("socket")
local socketutil = require("socketutil")
local util = require("util")

local Client = {}
Client.__index = Client

-- "https://books.example.com/" -> "https://books.example.com/api/v1"
function Client.normalizeServerUrl(input)
    local url = util.trim(input or "")
    if not url:match("^https?://[^/%s]+") or url:find("[%s%?#]") then return nil end
    url = url:gsub("/+$", ""):gsub("/api/v1/koreader$", "/api/v1")
    if not url:match("/api/v1$") then url = url .. "/api/v1" end
    return url
end

function Client.new(settings)
    return setmetatable({
        base = Client.normalizeServerUrl(settings.server_url),
        username = settings.username,
        userkey = settings.userkey,
        api_key = settings.api_key,
    }, Client)
end

function Client:hasLogin() return self.base ~= nil and self.username ~= nil and self.userkey ~= nil end
function Client:hasApiKey() return self.base ~= nil and self.api_key ~= nil and self.api_key ~= "" end

-- JSON null decodes to a truthy lightuserdata; turn it into nil.
local function scrubNulls(value)
    if value == rapidjson.null then return nil end
    if type(value) == "table" then
        for k, v in pairs(value) do value[k] = scrubNulls(v) end
    end
    return value
end

local function decode(raw)
    if raw == nil or raw == "" then return {} end
    local ok, decoded = pcall(rapidjson.decode, raw)
    if not ok or decoded == nil then return nil end
    return scrubNulls(decoded)
end

local function query(path, params)
    local keys = {}
    for k, v in pairs(params or {}) do
        if v ~= nil and v ~= "" then table.insert(keys, k) end
    end
    if #keys == 0 then return path end
    table.sort(keys)
    local parts = {}
    for _i, k in ipairs(keys) do
        table.insert(parts, util.urlEncode(k) .. "=" .. util.urlEncode(tostring(params[k])))
    end
    return path .. "?" .. table.concat(parts, "&")
end
Client.query = query

local function authHeaders(self, auth, token)
    if auth == "key" then
        return { ["authorization"] = "Bearer " .. tostring(self.api_key) }
    elseif auth == "session" then
        return { ["authorization"] = "Bearer " .. tostring(token) }
    elseif auth == "none" then
        return {}
    end
    return { ["x-auth-user"] = self.username, ["x-auth-key"] = self.userkey }
end

-- Only follows a redirect that stays on the same server, so a credential is
-- never handed to another host.
local function sameOriginRedirect(base, headers)
    local location = headers and (headers.location or headers.Location)
    if type(location) ~= "string" then return nil end
    local origin = base:match("^(https?://[^/]+)")
    if location:sub(1, 1) == "/" then return origin .. location end
    if location:sub(1, #origin + 1) == origin .. "/" then return location end
    return nil
end

-- Returns the raw body string, or nil, err (HTTP status number or transport
-- error string), raw error body.
function Client:raw(method, path, opts)
    opts = opts or {}
    local headers = authHeaders(self, opts.auth, opts.token)
    headers["accept"] = opts.accept or "application/json"
    local source
    if opts.body ~= nil then
        local json = rapidjson.encode(opts.body, { empty_table_as_array = true })
        source = ltn12.source.string(json)
        headers["content-type"] = "application/json"
        headers["content-length"] = tostring(#json)
    end

    local url = self.base .. path
    for _i = 1, 3 do
        local sink = {}
        socketutil:set_timeout(opts.block_timeout or socketutil.LARGE_BLOCK_TIMEOUT,
                               opts.total_timeout or socketutil.LARGE_TOTAL_TIMEOUT)
        local code, resp_headers, status = socket.skip(1, http.request{
            url = url, method = method, headers = headers, source = source,
            sink = ltn12.sink.table(sink), redirect = false,
        })
        socketutil:reset_timeout()
        if type(code) ~= "number" then return nil, tostring(status or code or "network error") end
        local body = table.concat(sink)
        local next_url = (code >= 300 and code < 400 and source == nil) and sameOriginRedirect(self.base, resp_headers)
        if next_url then
            url = next_url
        elseif code >= 200 and code < 300 then
            return body
        else
            return nil, code, body
        end
    end
    return nil, "too many redirects"
end

function Client:json(method, path, opts)
    local body, err, errbody = self:raw(method, path, opts)
    if not body then return nil, err, decode(errbody) end
    local decoded = decode(body)
    if decoded == nil then return nil, "invalid response" end
    return decoded
end

-- Library (KOReader login) ------------------------------------------------

function Client:checkLogin()
    return self:json("GET", "/koreader/users/auth")
end

function Client:books(params)
    return self:json("GET", query("/koreader/plugin/catalog/books", params))
end

function Client:recommendations()
    return self:json("GET", "/koreader/plugin/catalog/dashboard/discover")
end

function Client:book(id)
    return self:json("GET", "/koreader/plugin/catalog/books/" .. tostring(id))
end

-- Any redirect to an http(s) address, for requests that carry no credentials.
local function anyRedirect(_base, headers)
    local location = headers and (headers.location or headers.Location)
    if type(location) == "string" and location:match("^https?://") then return location end
    return nil
end

-- Streams url to local_path through a .part file, so an aborted download never
-- leaves a truncated file behind. opts: headers, redirect (a function deciding
-- where a redirect may go), max_bytes, block_timeout, total_timeout.
function Client:fetchTo(url, local_path, opts)
    local temp = local_path .. ".part"
    local headers = opts.headers
    headers["accept-encoding"] = "identity"
    local received, too_large

    local code, resp_headers, status, out
    for _i = 1, 5 do
        local open_err
        out, open_err = io.open(temp, "wb")
        if not out then return nil, tostring(open_err) end
        local file_sink = ltn12.sink.file(out)
        received, too_large = 0, false
        local sink = function(chunk, err)
            if chunk then
                received = received + #chunk
                if opts.max_bytes and received > opts.max_bytes then
                    too_large = true
                    return nil, "too large"
                end
            end
            return file_sink(chunk, err)
        end
        socketutil:set_timeout(opts.block_timeout or socketutil.FILE_BLOCK_TIMEOUT,
                               opts.total_timeout or socketutil.FILE_TOTAL_TIMEOUT)
        code, resp_headers, status = socket.skip(1, http.request{
            url = url, method = "GET", headers = headers, redirect = false, sink = sink,
        })
        socketutil:reset_timeout()
        pcall(function() out:close() end)
        local next_url = type(code) == "number" and code >= 300 and code < 400
            and opts.redirect(self.base, resp_headers)
        if not next_url then break end
        url = next_url
    end

    local function fail(err)
        util.removeFile(temp)
        return nil, err
    end
    if too_large then return fail("too large") end
    if code ~= 200 then return fail(type(code) == "number" and code or tostring(status or code or "network error")) end
    local size = lfs.attributes(temp, "size") or 0
    local expected = tonumber(resp_headers and resp_headers["content-length"])
    if size == 0 or (expected and size ~= expected) then return fail("incomplete download") end
    local ok, rename_err = os.rename(temp, local_path)
    if not ok then return fail(tostring(rename_err)) end
    return true
end

function Client:download(file_id, local_path)
    local headers = authHeaders(self, "login")
    headers["accept"] = "application/octet-stream"
    return self:fetchTo(self.base .. "/koreader/plugin/catalog/files/" .. tostring(file_id) .. "/download",
        local_path, { headers = headers, redirect = sameOriginRedirect })
end

local COVER_LIMIT = 4 * 1024 * 1024

-- A library book's cover, sized by the server for e-readers.
function Client:thumbnail(book_id, local_path)
    local headers = authHeaders(self, "login")
    headers["accept"] = "image/jpeg,image/*"
    return self:fetchTo(self.base .. "/koreader/plugin/catalog/books/" .. tostring(book_id) .. "/thumbnail",
        local_path, { headers = headers, redirect = sameOriginRedirect, max_bytes = COVER_LIMIT,
                      block_timeout = 10, total_timeout = 30 })
end

-- A cover from a metadata provider (Open Library, Google Books, ...). No
-- credentials go with it, so any redirect is fine.
function Client:externalCover(url, local_path)
    if type(url) ~= "string" or not url:match("^https?://") then return nil, "no cover" end
    return self:fetchTo(url, local_path, { headers = { ["accept"] = "image/*" }, redirect = anyRedirect,
                        max_bytes = COVER_LIMIT, block_timeout = 10, total_timeout = 30 })
end

-- Requests (API key) ------------------------------------------------------

-- Signs in once with the BookOrbit account password, creates an API key that
-- may only make book requests, and signs that session out again. The
-- password is never stored; only the returned key is.
function Client:createApiKey(username, password, key_name)
    local session, err, errbody = self:json("POST", "/auth/login", {
        auth = "none",
        body = { username = username, password = password, clientKind = "native", deviceLabel = key_name },
    })
    if not session then return nil, err, errbody end
    if type(session.accessToken) ~= "string" then return nil, "no session token" end

    local key
    -- The server may cap key lifetimes; take the longest it allows.
    for _i, days in ipairs({ 365, 90, 30 }) do
        key, err, errbody = self:json("POST", "/api-keys", {
            auth = "session", token = session.accessToken,
            body = { name = key_name, access = "write", permissions = { "book_request_access" }, expiresInDays = days },
        })
        if key or not (type(errbody) == "table" and errbody.errorCode == "API_KEY_EXPIRY_EXCEEDS_CAP") then break end
    end

    self:json("POST", "/auth/logout", {
        auth = "session", token = session.accessToken,
        body = session.refreshToken and { refreshToken = session.refreshToken } or nil,
    })
    if not key then return nil, err, errbody end
    if type(key.token) ~= "string" then return nil, "no key in response" end
    return key.token
end

function Client:checkApiKey()
    return self:json("GET", "/auth/me", { auth = "key" })
end

-- The metadata search the web app's request page uses. It is a server-sent
-- event stream that ends once every provider has answered; we read it whole.
function Client:searchWorks(params)
    local body, err, errbody = self:raw("GET", query("/metadata-fetch/stream", params), {
        auth = "key", accept = "text/event-stream", block_timeout = 30, total_timeout = 90,
    })
    if not body then return nil, err, decode(errbody) end
    local candidates = {}
    for event in (body:gsub("\r", "") .. "\n\n"):gmatch("(.-)\n\n") do
        -- Events with a name are provider status updates; candidates have none.
        if not event:find("^event:") and not event:find("\nevent:") then
            local data = event:match("^data:%s*(.-)$") or event:match("\ndata:%s*(.-)$")
            local candidate = data and decode(data)
            if type(candidate) == "table" and candidate.provider then
                table.insert(candidates, candidate)
            end
        end
    end
    return candidates
end

-- A metadata search result as the request form sends it. The server refuses
-- unknown fields and wrongly typed ones, so only valid values go in.
function Client.workPayload(c, kind)
    local p = {
        mediaKind = kind,
        title = c.displayTitle or c.title,
        authors = c.authors or {},
        subtitle = c.subtitle,
        seriesName = c.seriesName,
        isbn10 = c.isbn10,
        isbn13 = c.isbn13,
        providerKey = c.provider,
        providerId = c.providerId and tostring(c.providerId),
    }
    local index = tonumber(c.seriesIndex)
    if index and index >= 0 and index == math.floor(index) then p.seriesIndex = index end
    local year = tonumber(c.publishedYear)
    if year and year >= 0 and year <= 9999 then p.publishedYear = year end
    if type(c.coverUrl) == "string" and c.coverUrl:match("^https?://") then p.coverUrl = c.coverUrl end
    return p
end

function Client:availability(items)
    return self:json("POST", "/book-requests/availability", { auth = "key", body = { items = items } })
end

function Client:submitRequest(payload)
    return self:json("POST", "/book-requests", { auth = "key", body = payload })
end

function Client:myRequests()
    return self:json("GET", query("/book-requests", { limit = 50, sortBy = "createdAt", sortDir = "desc" }), { auth = "key" })
end

function Client:cancelRequest(id)
    return self:json("POST", "/book-requests/" .. tostring(id) .. "/cancel", { auth = "key" })
end

return Client
