--[[--
Remote page: jump to a print-book page number sent from anywhere.

While a book is open, this polls an ntfy.sh topic. A message like "142" jumps
to print page 142. A message like "142 the box contained another torch" (page
number plus the first words on that page) jumps to that exact text and keeps
it as a calibration point, so later page numbers in that book land closer.
A message like "Dungeon Crawler Carl | 142 | the box contained" first opens
the best-matching book from the library (also from the file browser).

Print page -> ebook position, in order of preference:
  1. Calibration points for this book (from quoted-text messages or the
     menu), extended by the automatic anchors outside their range.
  2. The publisher page list embedded in the EPUB (real print page labels).
  3. Automatic anchors: print page 1 at the first body chapter of the table
     of contents, the last print page at the end of the body, using the print
     page count from Open Library (or an estimate from the text length).
  4. For fixed-layout documents (PDF, CBZ...), the page number itself.

@module koplugin.remotepage
--]]--

local DocumentRegistry = require("document/documentregistry")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local T = ffiutil.template

local plugin_dir = debug.getinfo(1, "S").source:match("^@(.*/)") or ""
local defaults = dofile(plugin_dir .. (lfs.attributes(plugin_dir .. "config.lua", "mode") and "config.lua" or "config.example.lua"))

-- Only accept messages this recent when the book is first opened, so an old
-- request doesn't yank you to a stale page.
local MAX_MESSAGE_AGE = 600
local RETRY_INTERVAL = 60
local CHECK_INTERVAL = 0.5
local REQUEST_TIMEOUT = 30
-- Roughly 300 words per trade paperback page.
local CHARS_PER_PRINT_PAGE = 1800
-- Words needed after the page number to treat a message as a text quote.
local MIN_QUOTE_WORDS = 3
-- A page request survives opening its book for this long.
local PENDING_MAX_AGE = 120
-- Where to look for a book named in a message (plus KOReader's home folder).
local LIBRARY_ROOTS = { "/sdcard/Books", "/sdcard/Download", "/sdcard/Documents" }
local LIBRARY_MAX_DEPTH = 4
-- Share of the title's words that must appear in a file name to match.
local MIN_TITLE_MATCH = 0.75
local STOP_WORDS = {
    a = true, an = true, the = true, ["of"] = true, ["and"] = true, to = true,
    ["in"] = true, on = true, ["for"] = true, by = true, book = true,
}

-- Table of contents titles that start with these are not numbered body pages.
local FRONT_MATTER = {
    "cover", "title", "half title", "copyright", "contents", "table of contents",
    "dedication", "epigraph", "also by", "books by", "other books", "praise",
    "map", "maps", "frontispiece", "foreword", "preface", "front matter",
}
-- Trailing material that usually isn't counted in the print page total.
local END_MATTER = {
    "about the author", "about the publisher", "also by", "books by",
    "other books", "excerpt", "an excerpt", "preview", "a preview", "sneak peek",
    "a sneak peek", "newsletter", "reading group", "discussion", "connect",
    "thank you for reading", "dear reader", "copyright", "praise",
}

local function startsWithAny(title, prefixes)
    local lower = util.trim(title or ""):lower()
    for _, prefix in ipairs(prefixes) do
        if lower:find("^" .. prefix .. "%f[%W]") then
            return true
        end
    end
    return false
end

local function splitWords(text)
    local words = {}
    for word in text:gmatch("%S+") do
        table.insert(words, word)
    end
    return words
end

-- Subprocesses we stopped waiting for; reaped on later requests so they don't
-- linger as zombies. Module-level so it survives reopening a book.
local pids_to_collect = {}

local function collectPids()
    for i = #pids_to_collect, 1, -1 do
        if ffiutil.isSubProcessDone(pids_to_collect[i]) then
            table.remove(pids_to_collect, i)
        end
    end
end

-- The reader or file browser instance that polls; there is only ever one of
-- them on screen, but a closing one may still have a callback in flight.
local active_instance

local function titleWords(text)
    local words = {}
    for word in (text:lower():gsub("[^%w]+", " ")):gmatch("%S+") do
        if not STOP_WORDS[word] then
            table.insert(words, word)
        end
    end
    return words
end

local function listBooks()
    local books, seen = {}, {}
    local function walk(dir, depth)
        local ok, iter, dir_obj = pcall(lfs.dir, dir)
        if not ok then
            return
        end
        for name in iter, dir_obj do
            if name:sub(1, 1) ~= "." and name ~= "Android" then
                local path = dir .. "/" .. name
                local mode = lfs.attributes(path, "mode")
                if mode == "directory" then
                    if depth < LIBRARY_MAX_DEPTH and not name:match("%.sdr$") then
                        walk(path, depth + 1)
                    end
                elseif mode == "file" and DocumentRegistry:hasProvider(path) then
                    table.insert(books, path)
                end
            end
        end
    end
    local roots = { G_reader_settings:readSetting("home_dir"), unpack(LIBRARY_ROOTS) }
    for _, root in pairs(roots) do
        local real = ffiutil.realpath(root)
        if real and not seen[real] then
            seen[real] = true
            walk(real, 1)
        end
    end
    return books
end

-- Called in a subprocess.
local function httpGet(url)
    local http = require("socket.http")
    local ltn12 = require("ltn12")
    local socket = require("socket")
    local socketutil = require("socketutil")

    local sink = {}
    socketutil:set_timeout(10, 20)
    local code = socket.skip(1, http.request{
        url = url,
        method = "GET",
        sink = ltn12.sink.table(sink),
        headers = { ["User-Agent"] = socketutil.USER_AGENT },
    })
    socketutil:reset_timeout()
    if code ~= 200 then
        error("HTTP " .. tostring(code))
    end
    return table.concat(sink)
end

local RemotePage = WidgetContainer:extend{
    name = "remotepage",
    -- Also runs in the file browser, so a message naming a book can open it.
    is_doc_only = false,
}

function RemotePage:init()
    self.settings = G_reader_settings:readSetting("remotepage", {})
    if self.settings.enabled == nil then
        self.settings.enabled = true
    end
    self.jobs = {}
    self.poll_action = function() self:poll() end
    active_instance = self
    if self.ui.document then
        self.ui.menu:registerToMainMenu(self)
    else
        self:schedulePoll(2)
    end
end

function RemotePage:getSetting(key)
    local value = self.settings[key]
    if value == nil then
        return defaults[key]
    end
    return value
end

function RemotePage:onReaderReady()
    -- Finish a page request that had to open this book first.
    local pending = self.settings.pending
    if pending then
        self.settings.pending = nil
        G_reader_settings:saveSetting("remotepage", self.settings)
        if pending.page and self:isCurrentFile(pending.file)
                and os.time() - pending.time < PENDING_MAX_AGE then
            self:jumpTo(pending.page, pending.quote)
        end
    end
    self:schedulePoll(2)
    -- Look up the print page count ahead of the first message.
    UIManager:scheduleIn(5, function() self:ensurePrintPageCount() end)
end

function RemotePage:schedulePoll(seconds)
    UIManager:unschedule(self.poll_action)
    if self.polling or self.closed or active_instance ~= self then
        return -- the in-flight poll reschedules when it finishes
    end
    if self.settings.enabled and self:getSetting("server") ~= "" and self:getSetting("topic") ~= "" then
        UIManager:scheduleIn(seconds, self.poll_action)
    end
end

function RemotePage:stopPolling()
    UIManager:unschedule(self.poll_action)
    for job in pairs(self.jobs) do
        self:cancelJob(job)
    end
    self.polling = false
end

function RemotePage:shutDown()
    self.closed = true
    self:stopPolling()
end

RemotePage.onCloseDocument = RemotePage.shutDown
RemotePage.onCloseWidget = RemotePage.shutDown
RemotePage.onSuspend = RemotePage.stopPolling

function RemotePage:onResume()
    self:schedulePoll(2)
end

-- Runs fn in a forked subprocess so a slow network can't freeze the reader,
-- then calls callback with fn's string result, or nil on failure.
function RemotePage:runAsync(fn, callback)
    collectPids()
    local pid, read_fd = ffiutil.runInSubProcess(function(_pid, write_fd)
        local ok, result = pcall(fn)
        ffiutil.writeToFD(write_fd, ok and ("OK\n" .. tostring(result)) or ("ERR " .. tostring(result)), true)
    end, true)
    if not pid then
        logger.warn("RemotePage: could not start subprocess:", read_fd)
        callback(nil)
        return
    end
    local job = { pid = pid, read_fd = read_fd, started = os.time() }
    job.check = function()
        local has_output = ffiutil.getNonBlockingReadSize(read_fd) ~= 0
        local done = ffiutil.isSubProcessDone(pid)
        if not has_output and not done then
            if os.time() - job.started > REQUEST_TIMEOUT then
                logger.info("RemotePage: request timed out")
                self:cancelJob(job)
                callback(nil)
            else
                UIManager:scheduleIn(CHECK_INTERVAL, job.check)
            end
            return
        end
        self.jobs[job] = nil
        local output = ffiutil.readAllFromFD(read_fd) or ""
        if not done then
            table.insert(pids_to_collect, pid)
        end
        local result = output:match("^OK\n(.*)$")
        if not result then
            logger.info("RemotePage: request failed:", output)
        end
        callback(result)
    end
    self.jobs[job] = true
    UIManager:scheduleIn(CHECK_INTERVAL, job.check)
end

function RemotePage:cancelJob(job)
    UIManager:unschedule(job.check)
    ffiutil.terminateSubProcess(job.pid)
    ffiutil.readAllFromFD(job.read_fd)
    table.insert(pids_to_collect, job.pid)
    self.jobs[job] = nil
end

function RemotePage:pollUrl()
    local since = math.max(self.settings.last_time or 0, os.time() - MAX_MESSAGE_AGE)
    return string.format("%s/%s/json?poll=1&since=%d",
        self:getSetting("server"), self:getSetting("topic"), since)
end

function RemotePage:parseMessages(body)
    local json = require("json")
    local last_time = self.settings.last_time or 0
    local messages = {}
    for line in body:gmatch("[^\n]+") do
        local ok, msg = pcall(json.decode, line)
        if ok and type(msg) == "table" and msg.event == "message"
                and msg.id ~= self.settings.last_id
                and (msg.time or 0) >= last_time then
            table.insert(messages, msg)
        end
    end
    return messages
end

function RemotePage:poll()
    if self.closed or active_instance ~= self then
        return
    end
    self.polling = true
    local url = self:pollUrl()
    self:runAsync(function() return httpGet(url) end, function(body)
        self.polling = false
        if not body then
            self:schedulePoll(RETRY_INTERVAL)
            return
        end
        -- Only the newest request matters.
        local messages = self:parseMessages(body)
        local msg = messages[#messages]
        if msg then
            self.settings.last_id = msg.id
            self.settings.last_time = msg.time
            self.settings.last_message = msg.message
            G_reader_settings:saveSetting("remotepage", self.settings)
            self:handleMessage(msg.message or "")
        end
        self:schedulePoll(self:getSetting("interval"))
    end)
end

-- "142", "page 142" or "142 “The box contained another torch”" ->
-- 142, "The box contained another torch"
local function parseMessage(text)
    local number, rest = text:match("(%d+)(.*)")
    if not number then
        return nil
    end
    local quote = util.trim(rest)
    for _, edge in ipairs{ "^[%s%p]+", "^“", "^‘", "[%s\"']+$", "”$", "’$" } do
        quote = util.trim((quote:gsub(edge, "")))
    end
    if #splitWords(quote) < MIN_QUOTE_WORDS then
        quote = nil
    end
    return tonumber(number), quote
end

local function parsePagePart(part)
    local lower = util.trim(part):lower()
    return tonumber(lower:match("^page%s*(%d+)$") or lower:match("^p%.?%s*(%d+)$") or lower:match("^(%d+)$"))
end

-- "Book title | 142 | first words" (title and words optional),
-- "Book title page 142 first words", "Book title", or the plain forms
-- parseMessage accepts -> { book = ..., page = ..., quote = ... }
local function parseRequest(text)
    if not text:find("|", 1, true) then
        local book, rest = text:match("^(.-%a.-)%s+[Pp]age%s+(%d+.*)$")
        local page, quote = parseMessage(rest or text)
        if page and text:match("^%s*[Pp]?a?g?e?%s*%d") then
            return { page = page, quote = quote }
        elseif page and book then
            return { book = book, page = page, quote = quote }
        elseif not page and text:find("%a") then
            return { book = util.trim(text) }
        end
        return page and { page = page, quote = quote }
    end
    local parts = {}
    for part in (text .. "|"):gmatch("([^|]*)|") do
        table.insert(parts, util.trim(part))
    end
    local request = {}
    -- The page is the first number after the title; only a lone leading
    -- number is a page by itself (so "1491 | 12" is a book called 1491).
    local page_index
    for i = 2, #parts do
        if parsePagePart(parts[i]) then
            page_index = i
            break
        end
    end
    if not page_index and parsePagePart(parts[1]) then
        page_index = 1
    end
    if page_index then
        request.page = parsePagePart(parts[page_index])
        request.book = table.concat(parts, " ", 1, page_index - 1)
        local _, quote = parseMessage("0 " .. table.concat(parts, " ", page_index + 1))
        request.quote = quote
    else
        request.book = table.concat(parts, " ")
    end
    if util.trim(request.book) == "" then
        request.book = nil
    end
    if request.page or request.book then
        return request
    end
end

function RemotePage:isCurrentFile(file)
    return self.ui.document ~= nil
        and (ffiutil.realpath(file) or file) == (ffiutil.realpath(self.ui.document.file) or self.ui.document.file)
end

-- Best library match for a title, preferring file names that start with it,
-- the open book, and recently read books.
function RemotePage:findBook(title)
    local query = titleWords(title)
    if #query == 0 then
        return nil
    end
    local ReadHistory = require("readhistory")
    local best, best_score
    for _, file in ipairs(listBooks()) do
        local words = titleWords((file:match("([^/]+)$"):gsub("%.[^.]+$", "")))
        local present = {}
        for _, word in ipairs(words) do
            present[word] = true
        end
        local matched = 0
        for _, word in ipairs(query) do
            if present[word] then
                matched = matched + 1
            end
        end
        local score = matched / #query
        if score >= MIN_TITLE_MATCH then
            local is_prefix = true
            for i, word in ipairs(query) do
                if words[i] ~= word then
                    is_prefix = false
                    break
                end
            end
            if is_prefix then
                score = score + 0.5
            end
            if self:isCurrentFile(file) then
                score = score + 0.3
            end
            local history_index = ReadHistory:getIndexByFile(file)
            if history_index then
                score = score + 0.2 * (1 - math.min(history_index, 50) / 50)
            end
            if not best or score > best_score then
                best, best_score = file, score
            end
        end
    end
    return best
end

-- Opens file, then finishes the request in the new reader's onReaderReady.
function RemotePage:openBook(file, request)
    logger.info("RemotePage: opening", file)
    self.settings.pending = {
        file = ffiutil.realpath(file) or file,
        page = request.page,
        quote = request.quote,
        time = os.time(),
    }
    G_reader_settings:saveSetting("remotepage", self.settings)
    UIManager:nextTick(function()
        if self.ui.document then
            self.ui:switchDocument(file)
        else
            require("apps/reader/readerui"):showReader(file)
        end
    end)
end

function RemotePage:handleMessage(text)
    local request = parseRequest(text)
    if not request then
        logger.info("RemotePage: ignoring message without a page number or book:", text)
        return
    end
    logger.info("RemotePage: handling message:", text)
    if request.book then
        local file = self:findBook(request.book)
        if not file then
            UIManager:show(InfoMessage:new{
                text = T(_("Couldn't find a book matching “%1”."), request.book),
            })
            return
        end
        if not self:isCurrentFile(file) then
            return self:openBook(file, request)
        end
    elseif not self.ui.document then
        -- In the file browser with no book named: reopen the last book.
        local last_file = G_reader_settings:readSetting("lastfile")
        if last_file and lfs.attributes(last_file, "mode") == "file" then
            self:openBook(last_file, request)
        end
        return
    end
    if request.page then
        self:jumpTo(request.page, request.quote)
    end
end

function RemotePage:jumpTo(print_page, quote)
    self:ensurePrintPageCount(function()
        if quote and not self:isPaging() and self:gotoQuote(print_page, quote) then
            return
        end
        local target, method = self:resolvePrintPage(print_page)
        if not target then
            UIManager:show(InfoMessage:new{
                text = T(_("Got print page %1, but couldn't place it in this book.\n\nSend the page number with the first few words on that page, or use Menu → Remote page → Calibrate."), print_page),
            })
            return
        end
        self.ui.link:addCurrentLocationToStack()
        if target.page then
            self.ui:handleEvent(Event:new("GotoPage", target.page))
        else
            self.ui:handleEvent(Event:new("GotoPercent", target.percent * 100))
        end
        Notification:notify(T(_("Page %1 (%2)"), print_page, method), Notification.SOURCE_ALWAYS_SHOW)
    end)
end

-- Finds the quoted text nearest the estimated position, jumps to it and keeps
-- it as a calibration point.
function RemotePage:gotoQuote(print_page, quote)
    local estimate = self:resolvePrintPage(print_page)
    local xp = self:findText(quote, estimate and estimate.percent)
    if not xp then
        logger.info("RemotePage: quote not found:", quote)
        return false
    end
    self:addCalibrationPoint(print_page, self:getXPointerPosition(xp))
    self.ui.link:addCurrentLocationToStack()
    self.ui:handleEvent(Event:new("GotoXPointer", xp, xp))
    Notification:notify(T(_("Page %1 (found text, calibrated)"), print_page), Notification.SOURCE_ALWAYS_SHOW)
    return true
end

function RemotePage:findText(quote, near)
    local doc = self.ui.document
    local words = splitWords(quote)
    -- Retry with the start and end of long quotes, in case part was misheard.
    local attempts = { quote }
    if #words > 5 then
        table.insert(attempts, table.concat(words, " ", 1, 5))
        table.insert(attempts, table.concat(words, " ", #words - 4, #words))
    end
    for _, text in ipairs(attempts) do
        local ok, hits = pcall(doc.findAllText, doc, text, true, 0, 200, false, 0x00FF)
        if ok and type(hits) == "table" and #hits > 0 then
            local best, best_distance = hits[1].start, math.huge
            if near then
                for _, hit in ipairs(hits) do
                    local distance = math.abs(self:getXPointerPosition(hit.start) - near)
                    if distance < best_distance then
                        best, best_distance = hit.start, distance
                    end
                end
            end
            return best
        end
    end
end

function RemotePage:isPaging()
    return self.ui.paging ~= nil
end

-- Positions are stored as page numbers for fixed-layout documents and as a
-- fraction of the book for reflowable ones (so they survive font changes),
-- matching what GotoPercent expects.
function RemotePage:getCurrentPosition()
    if self:isPaging() then
        return self.ui:getCurrentPage()
    end
    return self.ui.rolling:getLastPercent()
end

function RemotePage:getXPointerPosition(xp)
    local doc = self.ui.document
    if self.ui.view.view_mode == "page" then
        return doc:getPageFromXPointer(xp) / doc:getPageCount()
    end
    return doc:getPosFromXPointer(xp) / doc.info.doc_height
end

-- Start and end of the numbered body text, as xpointers, from the table of
-- contents. Either may be nil (book start/end).
function RemotePage:getBodyRange()
    self.ui.toc:fillToc()
    local toc = self.ui.toc.toc or {}
    local start_index
    for i, item in ipairs(toc) do
        if item.xpointer and not startsWithAny(item.title, FRONT_MATTER) then
            start_index = i
            break
        end
    end
    if not start_index then
        return nil, nil
    end
    local finish
    for i = start_index + 1, #toc do
        if toc[i].xpointer and startsWithAny(toc[i].title, END_MATTER) then
            finish = toc[i].xpointer
            break
        end
    end
    return toc[start_index].xpointer, finish
end

function RemotePage:estimatePrintPages(start_xp, finish_xp)
    local doc = self.ui.document
    start_xp = start_xp or doc:getPageXPointer(1)
    finish_xp = finish_xp or doc:getPageXPointer(doc:getPageCount())
    local ok, text = pcall(doc.getTextFromXPointers, doc, start_xp, finish_xp)
    if ok and type(text) == "string" and #text > 0 then
        return math.max(1, math.floor(#text / CHARS_PER_PRINT_PAGE + 0.5))
    end
end

local function cleanTitle(title)
    title = title:gsub("%b()", ""):gsub("%b[]", ""):gsub(":.*$", "")
    return util.trim(title)
end

-- Looks up (once per book) how many pages the print edition has, then calls
-- callback. Stored in the book's settings as remotepage_print_pages.
function RemotePage:ensurePrintPageCount(callback)
    callback = callback or function() end
    if self:isPaging() or self.ui.doc_settings:has("remotepage_print_pages") then
        return callback()
    end
    if self.print_pages_waiters then
        table.insert(self.print_pages_waiters, callback)
        return
    end
    self.print_pages_waiters = { callback }

    local start_xp, finish_xp = self:getBodyRange()
    local estimate = self:estimatePrintPages(start_xp, finish_xp)
    local function finish(pages, source)
        if pages then
            self.ui.doc_settings:saveSetting("remotepage_print_pages", pages)
            self.ui.doc_settings:saveSetting("remotepage_print_pages_source", source)
        end
        local waiters = self.print_pages_waiters
        self.print_pages_waiters = nil
        for _, waiter in ipairs(waiters) do
            waiter()
        end
    end

    local props = self.ui.doc_props or {}
    local title = props.title and cleanTitle(props.title)
    if not title or title == "" then
        return finish(estimate, "text length")
    end
    local author = props.authors and util.trim((props.authors:gsub("\n.*", ""))) or ""
    local url = "https://openlibrary.org/search.json?limit=1&fields=number_of_pages_median"
        .. "&title=" .. util.urlEncode(title)
        .. (author ~= "" and ("&author=" .. util.urlEncode(author)) or "")
    self:runAsync(function() return httpGet(url) end, function(body)
        local pages
        if body then
            local ok, result = pcall(require("json").decode, body)
            local doc = ok and type(result) == "table" and type(result.docs) == "table" and result.docs[1]
            pages = type(doc) == "table" and tonumber(doc.number_of_pages_median) or nil
        end
        -- Distrust a lookup that wildly disagrees with the text length
        -- (probably a different book with the same title).
        if pages and estimate and (pages < estimate / 2 or pages > estimate * 2) then
            logger.info("RemotePage: ignoring Open Library page count", pages, "vs estimate", estimate)
            pages = nil
        end
        if pages then
            finish(pages, "Open Library")
        else
            finish(estimate, "text length")
        end
    end)
end

function RemotePage:getAutoAnchors()
    local pages = self.ui.doc_settings:readSetting("remotepage_print_pages")
    if self:isPaging() or not pages then
        return nil
    end
    local start_xp, finish_xp = self:getBodyRange()
    return {
        start = { print = 1, pos = start_xp and self:getXPointerPosition(start_xp) or 0 },
        finish = { print = pages, pos = finish_xp and self:getXPointerPosition(finish_xp) or 1 },
    }
end

function RemotePage:getPoints()
    return self.ui.doc_settings:readSetting("remotepage_points") or {}
end

-- Calibration points, plus the automatic anchors where they extend the range
-- without contradicting the points.
function RemotePage:getAnchors()
    local points = self:getPoints()
    local auto = self:getAutoAnchors()
    if not auto then
        return points
    end
    local anchors = {}
    local first, last = points[1], points[#points]
    if not first or (auto.start.print < first.print and auto.start.pos < first.pos) then
        table.insert(anchors, auto.start)
    end
    for _, p in ipairs(points) do
        table.insert(anchors, p)
    end
    if not last or (auto.finish.print > last.print and auto.finish.pos > last.pos) then
        table.insert(anchors, auto.finish)
    end
    return anchors
end

function RemotePage:interpolate(points, print_page)
    if #points == 1 then
        local p = points[1]
        if self:isPaging() then
            return p.pos + (print_page - p.print)
        end
        return p.pos * print_page / p.print
    end
    -- Use the two points bracketing the target (or the nearest end pair to
    -- extrapolate from).
    local a, b = points[1], points[2]
    for i = 2, #points do
        a, b = points[i - 1], points[i]
        if print_page <= b.print then
            break
        end
    end
    return a.pos + (print_page - a.print) * (b.pos - a.pos) / (b.print - a.print)
end

function RemotePage:resolvePrintPage(print_page)
    local has_points = #self:getPoints() > 0
    local pagemap = self.ui.pagemap
    if not has_points and pagemap and pagemap.has_pagemap_document_provided then
        -- Some print pages have no marker (e.g. blank pages); fall back to the
        -- closest earlier one.
        for n = print_page, math.max(1, print_page - 5), -1 do
            local _idx, rendered_page = pagemap:getPageLabelProps(pagemap:cleanPageLabel(tostring(n)))
            if rendered_page then
                return { page = rendered_page }, _("print page list")
            end
        end
    end

    local anchors = self:getAnchors()
    if #anchors > 0 then
        local pos = self:interpolate(anchors, print_page)
        local method = has_points and _("calibrated") or _("estimated")
        if self:isPaging() then
            local page = math.floor(pos + 0.5)
            page = math.max(1, math.min(page, self.ui.document:getPageCount()))
            return { page = page }, method
        end
        return { percent = math.max(0, math.min(pos, 1)) }, method
    end

    if self:isPaging() then
        return { page = math.min(print_page, self.ui.document:getPageCount()) }, _("uncalibrated")
    end
end

function RemotePage:addCalibrationPoint(print_page, pos)
    local points = self:getPoints()
    for i = #points, 1, -1 do
        if points[i].print == print_page then
            table.remove(points, i)
        end
    end
    table.insert(points, { print = print_page, pos = pos or self:getCurrentPosition() })
    table.sort(points, function(x, y) return x.print < y.print end)
    self.ui.doc_settings:saveSetting("remotepage_points", points)
end

function RemotePage:showCalibrateDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("Which print page is this?"),
        input_type = "number",
        input_hint = _("Page number in the physical book"),
        description = _("Match the top of this screen to the same spot in the physical book."),
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Save"),
                is_enter_default = true,
                callback = function()
                    local n = tonumber(dialog:getInputText())
                    if n and n > 0 then
                        UIManager:close(dialog)
                        self:addCalibrationPoint(n)
                        Notification:notify(T(_("Calibration points: %1"), #self:getPoints()), Notification.SOURCE_ALWAYS_SHOW)
                    end
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function RemotePage:showTopicDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("ntfy topic"),
        input = self:getSetting("topic"),
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Save"),
                is_enter_default = true,
                callback = function()
                    self.settings.topic = dialog:getInputText()
                    self.settings.last_id = nil
                    self.settings.last_time = nil
                    G_reader_settings:saveSetting("remotepage", self.settings)
                    UIManager:close(dialog)
                    self:schedulePoll(1)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function RemotePage:addToMainMenu(menu_items)
    menu_items.remote_page = {
        text = _("Remote page"),
        sorting_hint = "navi",
        sub_item_table = {
            {
                text = _("Listen for page numbers"),
                checked_func = function() return self.settings.enabled end,
                callback = function()
                    self.settings.enabled = not self.settings.enabled
                    G_reader_settings:saveSetting("remotepage", self.settings)
                    if self.settings.enabled then
                        self:schedulePoll(1)
                    else
                        self:stopPolling()
                    end
                end,
            },
            {
                text = _("Calibrate: this is print page…"),
                keep_menu_open = true,
                callback = function() self:showCalibrateDialog() end,
            },
            {
                text_func = function()
                    return T(_("Reset calibration (%1 points)"), #self:getPoints())
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self.ui.doc_settings:delSetting("remotepage_points")
                    self.ui.doc_settings:delSetting("remotepage_print_pages")
                    self.ui.doc_settings:delSetting("remotepage_print_pages_source")
                    touchmenu_instance:updateItems()
                    self:ensurePrintPageCount()
                end,
            },
            {
                text = _("Check now"),
                callback = function() self:schedulePoll(0) end,
            },
            {
                text_func = function()
                    return T(_("Topic: %1"), self:getSetting("topic"))
                end,
                keep_menu_open = true,
                callback = function() self:showTopicDialog() end,
                separator = true,
            },
            {
                text = _("Status"),
                keep_menu_open = true,
                callback = function()
                    local pagemap = self.ui.pagemap
                    UIManager:show(InfoMessage:new{
                        text = T(_("Topic: %1\nLast message: %2\nCalibration points: %3\nPrint pages: %4 (%5)\nBook has print page list: %6"),
                            self:getSetting("topic"),
                            self.settings.last_message or _("none"),
                            #self:getPoints(),
                            self.ui.doc_settings:readSetting("remotepage_print_pages") or "?",
                            self.ui.doc_settings:readSetting("remotepage_print_pages_source") or _("unknown"),
                            (pagemap and pagemap.has_pagemap_document_provided) and _("yes") or _("no")),
                    })
                end,
            },
        },
    }
end

return RemotePage
