-- Copy this file to config.lua and fill in your relay. Values changed from
-- the KOReader menu are stored in KOReader's settings and take precedence.
return {
    -- Your relay (see ../relay), e.g. "https://boox-relay.<you>.workers.dev".
    -- Any ntfy-compatible server works, including "https://ntfy.sh".
    server = "",
    -- A long random name only you know, e.g. "page-" .. `openssl rand -hex 12`.
    -- Anyone who knows it can send your reader page numbers.
    topic = "",
    -- Seconds between checks while KOReader is open. The Workers free plan
    -- allows 100,000 requests a day; every 10 seconds is about 8,640.
    interval = 10,
}
