--[[
Runs the plugin's HTTP client against a real BookOrbit server, with KOReader's
own LuaJIT, LuaSocket and rapidjson. Started by test/run.sh.

Env: BO_URL, BO_KO_USER, BO_KO_PASS (KOReader login), BO_USER, BO_PASS (account).
]]
require("setupkoenv")
-- What reader.lua sets up before any module that reads settings.
G_reader_settings = require("luasettings"):open(os.tmpname())
package.path = "/plugin/?.lua;" .. package.path

local md5 = require("ffi/sha2").md5
local Client = require("bookorbitstore_client")

local failures = 0
local function check(name, ok, detail)
    if not ok then failures = failures + 1 end
    print((ok and "PASS  " or "FAIL  ") .. name .. ((not ok and detail ~= nil) and ("  -> " .. tostring(detail)) or ""))
    return ok
end

local function env(name) return assert(os.getenv(name), name .. " is not set") end

local settings = {
    server_url = env("BO_URL"),
    username = env("BO_KO_USER"),
    userkey = md5(env("BO_KO_PASS")),
}

check("server address gets /api/v1", Client.normalizeServerUrl("https://x.example/") == "https://x.example/api/v1")
check("koreader address is folded", Client.normalizeServerUrl("https://x.example/api/v1/koreader") == "https://x.example/api/v1")
check("bad address is refused", Client.normalizeServerUrl("books.example") == nil)

-- Library, with the KOReader login.
local client = Client.new(settings)
check("KOReader login accepted", client:checkLogin() ~= nil)

local wrong = Client.new{ server_url = settings.server_url, username = settings.username, userkey = md5("nope") }
local _, err = wrong:checkLogin()
check("wrong KOReader password answers 401", err == 401, err)

local page, perr = client:books{ sort = "title", page = 1, size = 50 }
check("library lists books", page and #page.items >= 3, perr)
local book = page and page.items[1]

local found = client:books{ q = "Lighthouse", sort = "title" }
check("library search finds a title", found and found.items[1] and found.items[1].title == "The Quiet Lighthouse",
      found and found.items[1] and found.items[1].title)

local recs, rerr = client:recommendations()
check("recommendations answer", recs and type(recs.discover) == "table", rerr)

local detail, derr
if book then detail, derr = client:book(book.id) end
check("book page has files", detail and detail.files and detail.files[1] and detail.files[1].devicePath, derr)

local tmp = os.tmpname()
local ok, dlerr = client:download(detail.files[1].id, tmp)
local f = io.open(tmp, "rb")
local head = f and f:read(2)
if f then f:close() end
check("download writes the EPUB", ok and head == "PK", dlerr)
check("download leaves no .part file", io.open(tmp .. ".part") == nil)
os.remove(tmp)

local missing, merr = client:download(999999, os.tmpname())
check("download of a missing file fails cleanly", missing == nil and merr == 404, merr)

-- Requests, with an API key the client creates itself.
check("no key: requests are off", not client:hasApiKey())
local _, kerr = client:createApiKey(env("BO_USER"), "wrong-password", "test")
check("wrong account password is refused", kerr == 401, kerr)

local token, terr = client:createApiKey(env("BO_USER"), env("BO_PASS"), "KOReader store (test)")
check("account sign-in creates an API key", type(token) == "string" and token:match("^bok_"), terr)
settings.api_key = token
local keyed = Client.new(settings)
local me = keyed:checkApiKey()
check("key works", me and me.authenticationMethod == "api_key", me and me.authenticationMethod)
check("key holds only book requests",
      me and #(me.permissions or {}) == 1 and me.permissions[1] == "book_request_access",
      me and table.concat(me.permissions or {}, ","))

local candidates, serr = keyed:searchWorks{ title = "Down and Out in the Magic Kingdom", mediaKind = "ebook", resultsPerProvider = 5 }
check("metadata search streams candidates", candidates and #candidates > 0, serr)
local c = candidates and candidates[1]

local avail, aerr = keyed:availability{
    { title = "The Quiet Lighthouse", author = "Mara Lind", mediaKind = "ebook" },
    { title = c and (c.displayTitle or c.title) or "x", author = c and c.authors and c.authors[1], mediaKind = "ebook",
      isbn13 = c and c.isbn13, providerKey = c and c.provider, providerId = c and c.providerId and tostring(c.providerId) },
}
check("availability answers per item", avail and #avail == 2, aerr)
check("owned book is reported as owned", avail and avail[1].ownedBookId ~= nil)

-- The exact payload the store sends, so the server's strict validation is exercised.
local payload = Client.workPayload(c, "ebook")
local submitted, suberr, suberrbody = keyed:submitRequest(payload)
check("request is accepted", submitted and submitted.request and submitted.request.id,
      tostring(suberr) .. " " .. tostring(suberrbody and (type(suberrbody.message) == "table" and table.concat(suberrbody.message, "; ") or suberrbody.message)))

local typed, typederr, typedbody = keyed:submitRequest{ mediaKind = "audiobook", title = "Some Typed Title", authors = { "Some Author" } }
check("free-text request is accepted", typed and typed.request, tostring(typederr) .. " " .. tostring(typedbody and typedbody.message))

local again = keyed:submitRequest(payload)
check("asking twice joins the same request", again and again.request and submitted and again.request.id == submitted.request.id)

local mine, lerr = keyed:myRequests()
check("my requests lists both", mine and mine.items and #mine.items >= 2, lerr)

local cancelled, cerr, cbody
if typed then cancelled, cerr, cbody = keyed:cancelRequest(typed.request.id) end
check("request can be cancelled", cancelled and cancelled.status == "cancelled",
      tostring(cerr) .. " " .. tostring(cbody and cbody.message) .. " " .. tostring(cancelled and cancelled.status))

print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
os.exit(failures == 0 and 0 or 1)
