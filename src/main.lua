-- Spide Music (spidemusic.com): музыкальный плагин для YaJarvis.
-- Вход: Telegram (Spide_app_Bot: start -> ссылка -> poll -> токены) либо
-- email + пароль (POST /v1/auth/login); обновление сессии через /v1/auth/refresh.
-- API: api.spidemusic.com/v1 (Spotify-прокси Spide), поток — MP3 128/320 кбит.

local API_BASE = "https://api.spidemusic.com/v1"
local APP_VERSION = "99999"
local APP_VERSION_NAME = "99.0.0"

local function arr(t)
  if type(t) ~= "table" or #t == 0 then
    return jarvis.json.decode("[]")
  end
  return t
end

local function trim(s)
  return tostring(s or ""):match("^%s*(.-)%s*$")
end

local function norm(s)
  return jarvis.norm(tostring(s or ""))
end

local function enc(s)
  return jarvis.urlencode(tostring(s or ""))
end

local function strip_err(err)
  local msg = tostring(err or "неизвестная ошибка")
  local m = msg:match(":%d+:%s*(.+)$")
  if m then return m end
  return msg
end

local function value_id_str(v)
  if v == nil then return "" end
  if type(v) == "number" then
    if v ~= v or v == math.huge or v == -math.huge then return "" end
    if v == math.floor(v) then return string.format("%.0f", v) end
    return tostring(v)
  end
  return trim(v)
end

-- Единый id трека в Spide имеет префикс источника: sp_ (Spotify), yt_ (YouTube),
-- sc_ (SoundCloud), tg_ (Telegram). Поиск Spide возвращает «сырые» Spotify id —
-- нормализуем их к sp_-виду, чтобы ниже едино маршрутизировать стрим.
local function unify_id(id)
  id = trim(tostring(id or ""))
  if id == "" then return "" end
  if id:match("^sp_") or id:match("^yt_") or id:match("^sc_") or id:match("^tg_") or id:match("^generated_") then
    return id
  end
  -- Чисто цифровой id — это яндексовый трек (id Spotify всегда содержит буквы).
  -- Такой id оставляем как есть, чтобы ниже он маршрутизировался в «yandex».
  if id:match("^%d+$") then return id end
  return "sp_" .. id
end

local function source_of(id)
  id = trim(tostring(id or ""))
  if id:sub(1, 3) == "sp_" then return "spotify", id:sub(4) end
  if id:sub(1, 3) == "yt_" then return "youtube", id:sub(4) end
  if id:sub(1, 3) == "sc_" then return "soundcloud", id:sub(4) end
  if id:sub(1, 3) == "tg_" then return "telegram", id:sub(4) end
  if id:sub(1, 10) == "generated_" then return "generated", id end
  if id:match("^%d+$") then return "yandex", id end
  return "spotify", id
end

-- Состояние плеера объявляем заранее: функции разбора/поиска/стрима ниже
-- читают его (для яндексовых треков нужны название и автор при поиске версии).
local state

local function shuffle_list(list)
  local n = #list
  for i = n, 2, -1 do
    local j = jarvis.random(1, i)
    list[i], list[j] = list[j], list[i]
  end
  return list
end

----------------------------------------------------------------------------
-- Конфигурация, токены, устройство
----------------------------------------------------------------------------

local cfg = { email = "", password = "", quality = "MP3 320", proxy = "" }
local tokens = { access = "", refresh = "", name = "", email = "" }
local device_id = ""

local function save_tokens()
  if not jarvis.store then return end
  pcall(jarvis.store.set, "tokens", tokens)
end

local function load_tokens()
  if not jarvis.store then return end
  local ok, saved = pcall(jarvis.store.get, "tokens")
  if ok and type(saved) == "table" then
    tokens.access = trim(saved.access)
    tokens.refresh = trim(saved.refresh)
    tokens.name = trim(saved.name)
    tokens.email = trim(saved.email)
  end
end

local function load_device()
  if jarvis.store then
    local ok, saved = pcall(jarvis.store.get, "device")
    if ok and type(saved) == "string" and trim(saved) ~= "" then
      return trim(saved)
    end
  end
  local parts = {}
  for _ = 1, 4 do
    parts[#parts + 1] = string.format("%08x", math.floor(jarvis.random(0, 2147483647)))
  end
  local id = table.concat(parts)
  if jarvis.store then pcall(jarvis.store.set, "device", id) end
  return id
end

local function configured()
  return trim(cfg.email) ~= "" and cfg.password ~= ""
end

local function account_public()
  local login = tokens.email ~= "" and tokens.email or cfg.email
  return {
    id = "spide",
    label = login ~= "" and login or "Spide",
    login = login,
    display_name = tokens.name ~= "" and tokens.name or login,
  }
end

local function apply_settings(s)
  if type(s) ~= "table" then return end
  if s.email ~= nil then cfg.email = trim(s.email) end
  if s.password ~= nil then
    local p = tostring(s.password)
    -- Пустое значение поля password означает «оставить прежний секрет».
    if p ~= "" or cfg.password == "" then cfg.password = p end
  end
  if s.quality ~= nil then cfg.quality = trim(s.quality) end
  if cfg.quality == "" then cfg.quality = "MP3 320" end
  if s.proxy ~= nil then cfg.proxy = trim(s.proxy) end
  if cfg.proxy ~= "" then cfg.proxy = (cfg.proxy:gsub("/+$", "")) end
end

----------------------------------------------------------------------------
-- HTTP
----------------------------------------------------------------------------

local function base_headers()
  return {
    ["X-App-Version"] = APP_VERSION,
    ["X-App-Version-Name"] = APP_VERSION_NAME,
    ["X-Device-Id"] = device_id,
    ["X-Device-Model"] = "YaJarvis",
    ["X-Device-Manufacturer"] = "YaJarvis",
    ["X-Device-Os"] = "android",
    ["X-Audio-Fallback"] = "2",
    ["Accept"] = "application/json",
  }
end

local function raw_http(method, url, headers, body, timeout_ms)
  local opts = { method = method, headers = headers, timeout_ms = timeout_ms or 8000 }
  if body ~= nil then opts.body = body end
  local ok, res = pcall(jarvis.fetch, url, opts)
  if not ok then
    error("Spide: ошибка сети (" .. strip_err(res) .. ")")
  end
  return res
end

local function decode_body(res)
  local ok, data = pcall(jarvis.json.decode, res.body or "")
  if not ok or type(data) ~= "table" then return nil end
  return data
end

local function fail_msg(res)
  local data = decode_body(res)
  local code = ""
  if data ~= nil then
    if type(data.error) == "string" then
      code = trim(data.error)
    elseif type(data.error) == "table" then
      code = trim(data.error.code or data.error.message or data.error.name)
    elseif type(data.code) == "string" then
      code = trim(data.code)
    end
  end
  if res.status == 429 then
    return "Spide: слишком много запросов, попробуйте чуть позже"
  end
  if code == "invalid_credentials" then
    return "Spide: неверная почта или пароль"
  end
  if code == "email_domain_not_allowed" then
    return "Spide: этот домен почты не принимается сервисом"
  end
  if res.status == 401 or code == "session_expired" or code == "unauthorized" then
    return "Spide: сессия истекла — откройте настройки плагина и сохраните их заново"
  end
  if code ~= "" then
    return "Spide: " .. code
  end
  return "Spide: HTTP " .. tostring(res.status)
end

local function do_login()
  if not configured() then
    error("Spide не подключён: нажмите «Войти через Telegram» в карточке плагина (или укажите почту и пароль)")
  end
  local h = base_headers()
  h["Content-Type"] = "application/json"
  local body = jarvis.json.encode({ email = cfg.email, password = cfg.password })
  local res = raw_http("POST", API_BASE .. "/auth/login", h, body, 9000)
  if not res.ok then
    error(fail_msg(res))
  end
  local data = decode_body(res)
  if type(data) ~= "table" or trim(data.accessToken) == "" then
    error("Spide: неожиданный ответ сервера при входе")
  end
  tokens.access = trim(data.accessToken)
  tokens.refresh = trim(data.refreshToken or "")
  if type(data.user) == "table" then
    tokens.name = trim(data.user.displayName or data.user.name or "")
    tokens.email = trim(data.user.email or "")
  end
  if tokens.email == "" then tokens.email = cfg.email end
  save_tokens()
  return true
end

local function do_refresh()
  if trim(tokens.refresh) == "" then return false end
  local h = base_headers()
  h["Content-Type"] = "application/json"
  local body = jarvis.json.encode({ refreshToken = tokens.refresh })
  local ok, res = pcall(raw_http, "POST", API_BASE .. "/auth/refresh", h, body, 8000)
  if not ok or type(res) ~= "table" or not res.ok then
    tokens.access, tokens.refresh = "", ""
    save_tokens()
    return false
  end
  local data = decode_body(res)
  if type(data) ~= "table" or trim(data.accessToken) == "" then
    tokens.access, tokens.refresh = "", ""
    save_tokens()
    return false
  end
  tokens.access = trim(data.accessToken)
  tokens.refresh = trim(data.refreshToken or tokens.refresh)
  save_tokens()
  return true
end

----------------------------------------------------------------------------
-- Вход через Telegram (бот Spide_app_Bot), без почты и пароля:
--   POST /auth/telegram/start  -> { code, pollToken, botUsername }
--   пользователь открывает t.me/<bot>?start=<code> и жмёт Start
--   POST /auth/telegram/poll   -> pending | confirmed + accessToken/refreshToken
----------------------------------------------------------------------------

local TG_POLL_MS = 3000          -- опрос подтверждения
local TG_MAX_ATTEMPTS = 200      -- ~10 минут (срок жизни кода)

local tg = { poll_token = "", link = "", attempts = 0, timer = 0 }

local function tg_save()
  if not jarvis.store then return end
  pcall(jarvis.store.set, "tg", { poll_token = tg.poll_token, link = tg.link, attempts = tg.attempts })
end

local function tg_load()
  if not jarvis.store then return end
  local ok, saved = pcall(jarvis.store.get, "tg")
  if ok and type(saved) == "table" then
    tg.poll_token = trim(saved.poll_token)
    tg.link = trim(saved.link)
    tg.attempts = tonumber(saved.attempts) or 0
  end
end

local function tg_stop_polling()
  if tg.timer ~= 0 then
    pcall(jarvis.timers.cancel, tg.timer)
    tg.timer = 0
  end
end

local function tg_clear()
  tg.poll_token, tg.link, tg.attempts = "", "", 0
  tg_stop_polling()
  tg_save()
end

local function tg_finish(data)
  tokens.access = trim(data.accessToken)
  tokens.refresh = trim(data.refreshToken or "")
  if type(data.user) == "table" then
    tokens.name = trim(data.user.displayName or data.user.name or "")
    tokens.email = trim(data.user.email or "")
  end
  save_tokens()
  tg_clear()
  jarvis.status("Spide: вход через Telegram выполнен")
  jarvis.log("Spide: вход через Telegram для " .. (tokens.email ~= "" and tokens.email or "?"))
end

local function tg_poll_once()
  if trim(tg.poll_token) == "" then return end
  local h = base_headers()
  h["Content-Type"] = "application/json"
  local body = jarvis.json.encode({ pollToken = tg.poll_token })
  local ok, res = pcall(raw_http, "POST", API_BASE .. "/auth/telegram/poll", h, body, 9000)
  if not ok or type(res) ~= "table" then return end
  local data = decode_body(res)
  if type(data) ~= "table" then return end
  if data.status == "confirmed" and trim(data.accessToken) ~= "" then
    tg_finish(data)
    return
  end
  tg.attempts = tg.attempts + 1
  if tg.attempts >= TG_MAX_ATTEMPTS then
    jarvis.status("Spide: ссылка входа истекла")
    jarvis.log("Spide: срок действия ссылки Telegram истёк")
    tg_clear()
  else
    tg_save()
  end
end

-- Начать вход: запрашивает ссылку у сервера и запускает опрос подтверждения.
local function tg_start()
  local h = base_headers()
  h["Content-Type"] = "application/json"
  local ok, res = pcall(raw_http, "POST", API_BASE .. "/auth/telegram/start", h, "{}", 9000)
  local data = nil
  if ok and type(res) == "table" and res.ok then data = decode_body(res) end
  if type(data) ~= "table" or trim(data.code) == "" or trim(data.pollToken) == "" then
    local why = (ok and type(res) == "table") and ("HTTP " .. tostring(res.status)) or strip_err(res)
    error("Spide: не удалось получить ссылку входа (" .. why .. ")")
  end
  tg.poll_token = trim(data.pollToken)
  tg.link = "https://t.me/" .. trim(data.botUsername ~= "" and data.botUsername or "Spide_app_Bot") .. "?start=" .. trim(data.code)
  tg.attempts = 0
  tg_save()
  tg_stop_polling()
  tg.timer = jarvis.timers.every(TG_POLL_MS, tg_poll_once)
  jarvis.status("Spide: жду подтверждения в Telegram")
  jarvis.log("Spide: ссылка входа выдана, жду подтверждения")
  return tg.link
end

-- Основной запрос к API: вход при отсутствии токена, один повтор после refresh на 401.
local function api(method, path, body, timeout_ms)
  if trim(tokens.access) == "" then
    do_login()
  end
  local h = base_headers()
  h["Authorization"] = "Bearer " .. tokens.access
  local payload = nil
  if body ~= nil then
    h["Content-Type"] = "application/json"
    payload = type(body) == "string" and body or jarvis.json.encode(body)
  end
  local url = API_BASE .. path
  local res = raw_http(method, url, h, payload, timeout_ms or 8000)
  if res.status == 401 then
    if do_refresh() then
      h["Authorization"] = "Bearer " .. tokens.access
      res = raw_http(method, url, h, payload, timeout_ms or 8000)
    else
      tokens.access = ""
      save_tokens()
      error("Spide: сессия истекла — откройте настройки плагина и сохраните их заново")
    end
  end
  if not res.ok then
    error(fail_msg(res))
  end
  local data = decode_body(res)
  if data == nil then
    error("Spide: неверный формат ответа JSON")
  end
  return data
end

----------------------------------------------------------------------------
-- Треки и разбор ответов
----------------------------------------------------------------------------

local function parse_track(v)
  if type(v) ~= "table" then return nil end
  local inner = type(v.track) == "table" and v.track or v
  local id = unify_id(value_id_str(inner.id or inner.ID or inner.trackId))
  if id == "" then return nil end
  if inner.playable == false then return nil end
  local title = trim(inner.title or inner.Title)
  if title == "" then return nil end

  local authors = {}
  if type(inner.artists) == "table" then
    for _, a in ipairs(inner.artists) do
      if type(a) == "table" then
        local an = trim(a.name)
        if an ~= "" then authors[#authors + 1] = an end
      end
    end
  end
  local author = #authors > 0 and table.concat(authors, ", ") or ""
  if author == "" then
    author = trim(inner.author or inner.Author)
    if author == "" and type(inner.artist) == "string" then author = trim(inner.artist) end
  end

  local album = ""
  if type(inner.album) == "table" then
    album = trim(inner.album.title)
  end
  if album == "" then album = trim(inner.album_name or inner.Album) end

  local art = ""
  local cover = inner.cover
  if type(cover) == "string" then
    art = trim(cover)
  elseif type(cover) == "table" then
    art = trim(cover.url or cover.uri or cover.image)
  end
  if art ~= "" and not art:match("^https://") and not art:match("^http://") and not art:match("^data:") then
    art = ""
  end

  local dur_ms = tonumber(inner.durationMs)
  local duration = dur_ms and math.floor(dur_ms / 1000)
    or math.floor(tonumber(inner.Duration or inner.duration) or 0)

  local raw_id = id:match("^[a-z]+_(.+)$") or id
  local url = id:match("^sp_") and ("https://open.spotify.com/track/" .. raw_id) or ""

  return {
    ID = id,
    Title = title,
    Author = author,
    Album = album,
    Art = art,
    Url = url,
    Duration = duration,
  }
end

local function parse_tracks_array(list)
  local out = {}
  if type(list) ~= "table" then return out end
  for _, v in ipairs(list) do
    local t = parse_track(v)
    if t then out[#out + 1] = t end
  end
  return out
end

local function parse_collection(data)
  if type(data) ~= "table" then return {} end
  return parse_tracks_array(data.collection)
end

-- Элементы библиотеки/плейлистов: { trackId, trackData } — trackData это JSON
-- либо таблица с полями SpotifyTrackDto; иногда только trackId (доберём батчем).
local function unwrap_track(entry)
  if type(entry) ~= "table" then return nil end
  local td = entry.trackData
  if type(td) == "string" and td:sub(1, 1) == "{" then
    local ok, obj = pcall(jarvis.json.decode, td)
    if ok and type(obj) == "table" then td = obj end
  end
  if type(td) == "table" and next(td) ~= nil then
    local t = parse_track(td)
    if t then return t end
  end
  local t2 = parse_track(entry)
  if t2 then return t2 end
  local tid = value_id_str(entry.trackId)
  if tid ~= "" then
    local title = trim(entry.title)
    if title ~= "" then
      return {
        ID = unify_id(tid),
        Title = title,
        Author = trim(entry.author),
        Album = "",
        Art = "",
        Url = "",
        Duration = tonumber(entry.durationMs) and math.floor(tonumber(entry.durationMs) / 1000) or 0,
      }
    end
    return { ID = unify_id(tid), Title = "", Author = "", Album = "", Art = "", Url = "", Duration = 0, _need_fetch = true }
  end
  return nil
end

local function api_batch_tracks(ids)
  local raws = {}
  for _, id in ipairs(ids) do
    local src, raw = source_of(id)
    if src == "spotify" and raw ~= "" then raws[#raws + 1] = raw end
  end
  if #raws == 0 then return {} end
  local data = api("GET", "/spotify/tracks?ids=" .. enc(table.concat(raws, ",")), nil, 9000)
  return parse_collection(data)
end

local function parse_wrapped(entries)
  local out, missing = {}, {}
  if type(entries) ~= "table" then return out end
  for _, e in ipairs(entries) do
    local t = unwrap_track(e)
    if t then
      if t._need_fetch then
        t._need_fetch = nil
        missing[#missing + 1] = t.ID
        out[#out + 1] = t
      else
        out[#out + 1] = t
      end
    end
  end
  if #missing > 0 then
    local ok, fetched = pcall(api_batch_tracks, missing)
    if ok and type(fetched) == "table" and #fetched > 0 then
      local by_id = {}
      for _, t in ipairs(fetched) do by_id[t.ID] = t end
      for i, t in ipairs(out) do
        local full = by_id[t.ID]
        if full then out[i] = full end
      end
    end
  end
  return out
end

----------------------------------------------------------------------------
-- Эндпоинты
----------------------------------------------------------------------------

local function api_search_tracks(q, limit, offset)
  local data = api("GET",
    "/spotify/search?type=tracks&q=" .. enc(q) ..
    "&limit=" .. tostring(limit or 10) .. "&offset=" .. tostring(offset or 0),
    nil, 9000)
  return parse_collection(data)
end

-- Яндекс отдаёт стрим в AAC, а колонка (jarvis.audio.play) декодирует только MP3.
-- Поэтому яндексовый трек проигрываем через его версию в Spotify: ищем по
-- «автор + название», кешируем совпадение в jarvis.store.
local yx_map = {}
local yx_loaded = false

local function yx_load()
  if yx_loaded then return end
  yx_loaded = true
  if not jarvis.store then return end
  local ok, saved = pcall(jarvis.store.get, "yxmap")
  if ok and type(saved) == "table" then
    for k, v in pairs(saved) do
      if type(k) == "string" and type(v) == "string" then yx_map[k] = v end
    end
  end
end

local function yx_save()
  if not jarvis.store then return end
  pcall(jarvis.store.set, "yxmap", yx_map)
end

local function yx_to_spotify(raw, title, author)
  raw = trim(tostring(raw or ""))
  if raw == "" then return "" end
  yx_load()
  if trim(yx_map[raw]) ~= "" then return yx_map[raw] end
  title = trim(title or "")
  if title == "" then return "" end
  author = trim(author or "")
  local q = author ~= "" and (author .. " " .. title) or title
  local ok, list = pcall(api_search_tracks, q, 5, 0)
  if not ok or type(list) ~= "table" or #list == 0 then return "" end
  local tl, al = title:lower(), author:lower()
  local first, exact = "", ""
  for _, t in ipairs(list) do
    local src, sp = source_of(t.ID)
    if src == "spotify" and sp ~= "" then
      if first == "" then first = sp end
      local tt, ta = trim(t.Title):lower(), trim(t.Author):lower()
      local title_ok = tt ~= "" and (tt == tl or tt:find(tl, 1, true) or tl:find(tt, 1, true))
      local author_ok = al == "" or ta == "" or ta:find(al, 1, true) or al:find(ta, 1, true)
      if title_ok and author_ok then
        exact = sp
        break
      end
    end
  end
  local sp = exact ~= "" and exact or first
  if sp ~= "" then
    yx_map[raw] = sp
    yx_save()
  end
  return sp
end

local function api_chart(limit)
  local data = api("GET", "/spotify/chart?limit=" .. tostring(limit or 50), nil, 9000)
  return parse_collection(data)
end

local function api_similar(id)
  local src, raw = source_of(id)
  if src ~= "spotify" and src ~= "youtube" then
    local t = (state and state.track and state.track.ID == id) and state.track or nil
    local sp = yx_to_spotify(raw, t and t.Title, t and t.Author)
    if sp == "" then error("Spide: нет Spotify-версии этого трека") end
    src, raw = "spotify", sp
  end
  local prefix = (src == "youtube") and "youtube" or "spotify"
  local data = api("GET", "/" .. prefix .. "/tracks/" .. enc(raw) .. "/similar", nil, 9000)
  return parse_collection(data)
end

local function api_track(id)
  local src, raw = source_of(id)
  if src ~= "spotify" and src ~= "youtube" then
    local t = (state and state.track and state.track.ID == id) and state.track or nil
    local sp = yx_to_spotify(raw, t and t.Title, t and t.Author)
    if sp == "" then error("Spide: для этого трека нет версии в Spotify — добавьте его поиском") end
    src, raw = "spotify", sp
  end
  local prefix = (src == "youtube") and "youtube" or "spotify"
  local data = api("GET", "/" .. prefix .. "/tracks/" .. enc(raw), nil, 8000)
  local t = parse_track(data)
  if not t then error("Spide: трек не найден") end
  return t
end

local function api_likes(limit, offset)
  local data = api("GET",
    "/library/likes?limit=" .. tostring(limit or 50) .. "&offset=" .. tostring(offset or 0),
    nil, 9000)
  if type(data) ~= "table" then return {}, 0 end
  local list = parse_wrapped(data.tracks)
  return list, tonumber(data.total) or #list
end

local function api_playlists()
  local data = api("GET", "/playlists", nil, 9000)
  local out = {}
  if type(data) == "table" and type(data.playlists) == "table" then
    for _, p in ipairs(data.playlists) do
      if type(p) == "table" then
        local id = value_id_str(p.id)
        local title = trim(p.title)
        if id ~= "" and title ~= "" then
          out[#out + 1] = {
            ID = id,
            Title = title,
            Author = trim(p.ownerName),
            Thumb = trim(p.coverUrl or p.lastTrackCoverUrl),
            Count = tonumber(p.trackCount) or 0,
          }
        end
      end
    end
  end
  return out
end

local function api_playlist_tracks(pid)
  local data = api("GET", "/playlists/" .. enc(pid), nil, 9000)
  local title = ""
  if type(data) == "table" and type(data.playlist) == "table" then
    title = trim(data.playlist.title)
  end
  local tracks = type(data) == "table" and parse_wrapped(data.tracks) or {}
  return tracks, title
end

local function api_history(limit)
  local data = api("GET", "/library/history?limit=" .. tostring(limit or 30), nil, 9000)
  if type(data) ~= "table" then return {} end
  return parse_wrapped(data.tracks)
end

-- Колонка не умеет отправлять HTTP-заголовки. Ссылка, выданная С заголовком
-- X-Device-Id, без него даёт 403. Но если выдать ссылку БЕЗ этого заголовка,
-- она ни к какому устройству не привязана и играет у плеера напрямую —
-- это автономный путь, без ПК. Старый вариант с прокси на ПК (stream_proxy.py)
-- остаётся запасным: если cfg.proxy задан — используем его.
local function via_proxy(url)
  local p = trim(cfg.proxy)
  if p == "" then return url end
  if trim(device_id) == "" then device_id = load_device() end
  return p .. "/s?u=" .. enc(url) .. "&d=" .. enc(device_id)
end

-- Выдача ссылки потока без привязки к устройству (автономное воспроизведение).
local function stream_url_free(path)
  local h = base_headers()
  h["X-Device-Id"] = nil
  h["Authorization"] = "Bearer " .. tokens.access
  local res = raw_http("GET", API_BASE .. path, h, nil, 9000)
  if not res.ok then error(fail_msg(res)) end
  local data = decode_body(res)
  local url = type(data) == "table" and trim(data.url) or ""
  if url == "" then error("Spide: сервис не вернул ссылку на аудиопоток") end
  return url
end

-- Ссылка для плеера: по умолчанию — автономная (без привязки к устройству),
-- без заголовков и без ПК. Если в настройках задан прокси — идём через него.
local function player_url(path)
  local p = trim(cfg.proxy)
  if p ~= "" then
    local h = base_headers()
    h["Authorization"] = "Bearer " .. tokens.access
    local res = raw_http("GET", API_BASE .. path, h, nil, 9000)
    if not res.ok then error(fail_msg(res)) end
    local data = decode_body(res)
    local url = type(data) == "table" and trim(data.url) or ""
    if url == "" then error("Spide: сервис не вернул ссылку на аудиопоток") end
    return via_proxy(url)
  end
  return stream_url_free(path)
end

local function resolve_stream_url(id, track)
  local src, raw = source_of(id)
  if src == "yandex" or src == "soundcloud" or src == "telegram" or src == "generated" then
    local t = track or (state and state.track) or nil
    local sp = yx_to_spotify(raw, t and t.Title, t and t.Author)
    if sp == "" then
      error("Spide: для этого трека не нашёл версию в Spotify — попробуйте другой трек")
    end
    if t and t.ID == id then t.ID = "sp_" .. sp end
    src, raw = "spotify", sp
  end
  local q = cfg.quality:find("128", 1, true) and "MP3_128" or "MP3_320"
  local path
  if src == "youtube" then
    path = "/youtube/tracks/" .. enc(raw) .. "/stream?format=" .. q .. "&purpose=download"
  elseif src == "spotify" then
    path = "/spotify/tracks/" .. enc(raw) .. "/stream?quality=" .. q .. "&purpose=download"
  else
    error("Spide: треки из источника «" .. src .. "» пока не воспроизводятся на колонке")
  end
  return player_url(path)
end

----------------------------------------------------------------------------
-- Состояние плеера
----------------------------------------------------------------------------

local function empty_track()
  return { ID = "", Title = "", Author = "", Album = "", Art = "", Url = "", Duration = 0 }
end

state = {
  phase = "idle", -- idle | buffering | playing | paused
  track = empty_track(),
  pos = 0,
  dur = 0,
  queue = {},
  related = {},
  played = {},
  prev_stack = {},
  radio = false,
  playlist = false,
  collection_title = "",
  is_repeat = false,
  repeat_all = false,
  error = "",
  audio_gen = 0,
  consecutive_errors = 0,
  liked_ids = {},
  liked_at = 0,
  liked_total = 0,
  history = {},
  fill_at = 0,
}

local function is_playing()
  return state.phase == "playing" or state.phase == "buffering"
end

local function is_active()
  return state.phase ~= "idle" and state.track.ID ~= ""
end

local function remote_state()
  local active = is_active()
  local status_text
  if state.phase == "idle" then
    status_text = state.error ~= "" and state.error or "Сейчас ничего не играет"
  elseif state.phase == "buffering" then
    status_text = "Загружаю Spide Music"
  elseif state.phase == "paused" then
    status_text = "На паузе «" .. state.track.Title .. "»"
  else
    status_text = "Играет «" .. state.track.Title .. "»"
  end
  return {
    playing = is_playing(),
    active = active,
    paused = state.phase == "paused",
    proposal = false,
    personal_search = false,
    ["repeat"] = state.is_repeat,
    cur = active and state.track or empty_track(),
    pos = active and (math.floor((state.pos or 0) * 10 + 0.5) / 10) or 0,
    status = status_text,
  }
end

local function build_snapshot()
  local active = is_active()
  local next_list = {}
  for _, t in ipairs(state.queue) do
    next_list[#next_list + 1] = t
    if #next_list >= 50 then break end
  end
  if #next_list < 50 and state.radio then
    for _, t in ipairs(state.related) do
      next_list[#next_list + 1] = t
      if #next_list >= 50 then break end
    end
  end
  local liked_list = {}
  for id, yes in pairs(state.liked_ids) do
    if yes then liked_list[#liked_list + 1] = id end
  end
  local hist = {}
  for i = 1, math.min(30, #state.history) do
    hist[i] = state.history[i]
  end
  local tr = active and state.track or empty_track()
  local dur = 0
  if active then
    dur = (state.dur and state.dur > 0) and state.dur or (tr.Duration or 0)
  end
  return {
    source = "spide",
    source_name = "Spide Music",
    playing = is_playing(),
    paused = state.phase == "paused",
    loading = state.phase == "buffering",
    track = tr,
    album = active and tr.Album or "",
    cover = active and tr.Art or "",
    link = active and tr.Url or "",
    pos = active and (state.pos or 0) or 0,
    dur = dur,
    next = arr(next_list),
    queue = #state.queue,
    wave = state.radio,
    can_reorder = true,
    can_next = true,
    repeat_mode = state.is_repeat and "one" or state.repeat_all and "all" or "off",
    radio = state.radio,
    ["repeat"] = state.is_repeat,
    liked = active and tr.ID ~= "" and (state.liked_ids[tr.ID] == true) or false,
    can_like = true,
    liked_ids = arr(liked_list),
    history = arr(hist),
    error = state.error,
  }
end

local function ok_reply(value)
  return { state = remote_state(), value = value }
end

local function api_set_like(id, liked)
  if liked then
    api("POST", "/library/likes", { trackId = id }, 8000)
  else
    api("DELETE", "/library/likes/" .. enc(id), nil, 8000)
  end
  if liked then
    state.liked_ids[id] = true
    state.liked_total = (state.liked_total or 0) + 1
  else
    if state.liked_ids[id] then
      state.liked_total = math.max(0, (state.liked_total or 1) - 1)
    end
    state.liked_ids[id] = nil
  end
  state.liked_at = jarvis.now()
end

----------------------------------------------------------------------------
-- История и лайки (кеш)
----------------------------------------------------------------------------

local function load_history()
  if not jarvis.store then return end
  local ok, saved = pcall(jarvis.store.get, "history")
  if ok and type(saved) == "table" then
    local out = {}
    for _, t in ipairs(saved) do
      if type(t) == "table" and trim(t.ID) ~= "" and trim(t.Title) ~= "" then
        out[#out + 1] = {
          ID = trim(t.ID),
          Title = trim(t.Title),
          Author = trim(t.Author),
          Album = trim(t.Album),
          Art = trim(t.Art),
          Url = trim(t.Url),
          Duration = tonumber(t.Duration) or 0,
          Updated = tonumber(t.Updated) or 0,
        }
        if #out >= 40 then break end
      end
    end
    state.history = out
  end
end

local function save_history()
  if not jarvis.store then return end
  pcall(jarvis.store.set, "history", state.history)
end

local function record_history(track)
  if not track or trim(track.ID) == "" then return end
  local first = state.history[1]
  if first and first.ID == track.ID then
    first.Updated = jarvis.now()
    save_history()
    return
  end
  table.insert(state.history, 1, {
    ID = track.ID,
    Title = track.Title,
    Author = track.Author,
    Album = track.Album,
    Art = track.Art,
    Url = track.Url,
    Duration = track.Duration or 0,
    Updated = jarvis.now(),
  })
  while #state.history > 40 do table.remove(state.history) end
  save_history()
end

local function ensure_liked(force)
  local now = jarvis.now()
  if not force and state.liked_at > 0 and now - state.liked_at < 60000 then return end
  state.liked_at = now
  local ok, list, total = pcall(api_likes, 50, 0)
  if not ok then return end
  local ids = {}
  if type(list) == "table" then
    for _, t in ipairs(list) do ids[t.ID] = true end
  end
  state.liked_ids = ids
  state.liked_total = tonumber(total) or #list or 0
end

----------------------------------------------------------------------------
-- Воспроизведение
----------------------------------------------------------------------------

local function push_prev(track)
  if not track or trim(track.ID) == "" then return end
  local last = state.prev_stack[#state.prev_stack]
  if not last or last.ID ~= track.ID then
    state.prev_stack[#state.prev_stack + 1] = track
    if #state.prev_stack > 30 then
      table.remove(state.prev_stack, 1)
    end
  end
end

local function stop_audio_only()
  if jarvis.audio then
    pcall(jarvis.audio.stop)
  end
  state.audio_gen = state.audio_gen + 1
end

local function start_track(track, start_sec)
  start_sec = tonumber(start_sec) or 0
  if start_sec < 0 then start_sec = 0 end
  if is_active() and state.track.ID ~= "" and state.track.ID ~= track.ID then
    push_prev(state.track)
  end
  state.track = track
  state.pos = start_sec
  state.dur = track.Duration or 0
  state.phase = "buffering"
  state.error = ""
  record_history(track)

  local ok_url, url = pcall(resolve_stream_url, track.ID, track)
  if not ok_url then
    state.phase = "idle"
    state.error = strip_err(url)
    error(state.error)
  end

  local ok_play, res = pcall(jarvis.audio.play, url, {
    start_sec = start_sec,
    duration = track.Duration or 0,
  })
  if not ok_play then
    state.phase = "idle"
    state.error = "Не удалось начать воспроизведение: " .. strip_err(res)
    error(state.error)
  end
  state.audio_gen = tonumber(res and res.generation) or (state.audio_gen + 1)
  if start_sec < 0.5 then state.pos = 0 end
  return track
end

-- tracks: список треков (первый играется сразу).
-- opts: replace (вместо очереди), radio, playlist, shuffle, queue_only, title, prefix
local function begin_batch(tracks, opts)
  opts = opts or {}
  if opts.shuffle then shuffle_list(tracks) end
  if #tracks == 0 then error(opts.empty_err or "Список треков пуст") end
  if opts.queue_only and is_active() and state.track.ID ~= "" then
    for _, t in ipairs(tracks) do state.queue[#state.queue + 1] = t end
    return tracks[1], true
  end
  local first = table.remove(tracks, 1)
  state.radio = opts.radio == true
  state.playlist = opts.playlist == true
  state.collection_title = opts.title or ""
  if opts.replace ~= false then
    state.queue, state.related, state.played = {}, {}, {}
    if type(opts.prefix) == "table" then
      for _, t in ipairs(opts.prefix) do state.played[#state.played + 1] = t end
    end
    for _, t in ipairs(tracks) do state.queue[#state.queue + 1] = t end
  else
    for _, t in ipairs(tracks) do state.related[#state.related + 1] = t end
  end
  start_track(first, 0)
  return first, false
end

local function halt(pause)
  stop_audio_only()
  if pause and is_active() and state.track.ID ~= "" then
    state.phase = "paused"
  else
    state.phase = "idle"
    state.track = empty_track()
    state.pos = 0
    state.dur = 0
    state.radio = false
    state.playlist = false
  end
  if not pause then
    state.error = ""
  end
end

local function advance_next()
  if state.is_repeat and state.track.ID ~= "" then
    return start_track(state.track, 0)
  end
  if state.playlist or state.repeat_all then
    if state.track.ID ~= "" then state.played[#state.played + 1] = state.track end
    if #state.queue == 0 and state.repeat_all and #state.related == 0 then
      state.queue, state.played = state.played, {}
    end
  end
  if #state.queue > 0 then
    return start_track(table.remove(state.queue, 1), 0)
  end
  if state.playlist then
    halt(false)
    return nil
  end
  if #state.related > 0 then
    return start_track(table.remove(state.related, 1), 0)
  end
  -- Автопродолжение: похожие треки вместо остановки.
  if state.track.ID ~= "" then
    local ok, list = pcall(api_similar, state.track.ID)
    if ok and type(list) == "table" then
      local seen = { [state.track.ID] = true }
      for _, t in ipairs(state.played) do seen[t.ID] = true end
      local fresh = {}
      for _, t in ipairs(list) do
        if not seen[t.ID] then
          seen[t.ID] = true
          fresh[#fresh + 1] = t
        end
        if #fresh >= 20 then break end
      end
      if #fresh > 0 then
        state.radio = true
        state.playlist = false
        local head = table.remove(fresh, 1)
        for _, t in ipairs(fresh) do state.related[#state.related + 1] = t end
        return start_track(head, 0)
      end
    end
  end
  halt(false)
  return nil
end

local function fill_similar()
  if not state.radio or state.playlist or state.repeat_all then return end
  if #state.related >= 15 or jarvis.now() < state.fill_at then return end
  state.fill_at = jarvis.now() + 5000
  if state.track.ID == "" then return end
  local ok, list = pcall(api_similar, state.track.ID)
  if not ok or type(list) ~= "table" then return end
  local seen = { [state.track.ID] = true }
  for _, t in ipairs(state.queue) do seen[t.ID] = true end
  for _, t in ipairs(state.related) do seen[t.ID] = true end
  for _, t in ipairs(state.played) do seen[t.ID] = true end
  for _, t in ipairs(list) do
    if #state.related >= 30 then break end
    if not seen[t.ID] then
      seen[t.ID] = true
      state.related[#state.related + 1] = t
    end
  end
end

local function on_tick()
  if not (state.phase == "playing" or state.phase == "buffering") then return end
  if not jarvis.audio then return end
  local ok, ast = pcall(jarvis.audio.state)
  if not ok or type(ast) ~= "table" then return end
  if tonumber(ast.generation) ~= state.audio_gen then return end
  if ast.playing then
    state.phase = "playing"
    state.pos = tonumber(ast.pos) or state.pos
    if (tonumber(ast.dur) or 0) > 0 then state.dur = tonumber(ast.dur) end
    state.consecutive_errors = 0
    fill_similar()
  elseif ast.ended then
    local err = trim(ast.error)
    if err ~= "" then
      jarvis.log("Spide: " .. err)
      state.error = err
      state.consecutive_errors = (state.consecutive_errors or 0) + 1
      if state.consecutive_errors >= 3 then
        halt(false)
        state.error = err
        return
      end
    else
      state.consecutive_errors = 0
    end
    local ok_adv, adv_err = pcall(advance_next)
    if not ok_adv then
      state.error = strip_err(adv_err)
      state.consecutive_errors = (state.consecutive_errors or 0) + 1
      if state.consecutive_errors >= 3 then halt(false) end
    end
  end
end

----------------------------------------------------------------------------
-- Подборки: избранное, чарт, плейлисты, радио
----------------------------------------------------------------------------

local function fetch_liked_tracks(max)
  max = max or 150
  local out = {}
  local offset = 0
  while #out < max do
    local ok, page, total = pcall(api_likes, 50, offset)
    if not ok or type(page) ~= "table" or #page == 0 then break end
    for _, t in ipairs(page) do out[#out + 1] = t end
    offset = offset + #page
    if #page < 50 then break end
    local tot = tonumber(total) or 0
    if tot > 0 and offset >= tot then break end
    if offset >= max then break end
  end
  return out
end

local function apply_index(tracks, index)
  local idx = math.floor(tonumber(index) or 0)
  if idx <= 0 or idx >= #tracks then return tracks, {} end
  local prefix = {}
  for k = 1, idx do prefix[k] = tracks[k] end
  local rest = {}
  for k = idx + 1, #tracks do rest[#rest + 1] = tracks[k] end
  return rest, prefix
end

local function play_liked(shuffle, queue_only, index)
  local tracks = fetch_liked_tracks(150)
  if #tracks == 0 then
    error("В избранном Spide пока нет треков — отметьте любимые в приложении")
  end
  if shuffle then shuffle_list(tracks) end
  local rest, prefix = apply_index(tracks, index)
  local first, queued = begin_batch(rest, {
    replace = true, playlist = true, radio = false,
    queue_only = queue_only, prefix = prefix, title = "Любимые треки",
  })
  if queued then
    return { track = first, queued = true, title = "Любимые треки" }
  end
  return { track = first, title = "Любимые треки" }
end

local function start_radio(shuffle)
  local seeds = {}
  local ok, chart = pcall(api_chart, 30)
  if ok and type(chart) == "table" then seeds = chart end
  if #seeds == 0 then
    local ok2, hist = pcall(api_history, 20)
    if ok2 and type(hist) == "table" then seeds = hist end
  end
  if #seeds == 0 then error("Spide не вернул подборку для радио") end
  if shuffle then shuffle_list(seeds) end
  local first = begin_batch(seeds, { replace = true, radio = true, playlist = false })
  return { track = first, title = "Радио Spide" }
end

----------------------------------------------------------------------------
-- Распознавание запросов
----------------------------------------------------------------------------

local LIKED_WORDS = { "лайк", "понравивш", "любим", "избран", "мне нравится", "мои лайки", "liked" }

local function is_liked_query(q)
  local n = norm(q)
  if n == "" then return false end
  for _, w in ipairs(LIKED_WORDS) do
    if n:find(w, 1, true) then return true end
  end
  return false
end

local RADIO_WORDS = { "волна", "что-нибудь", "что нибудь", "посоветуй", "подбери", "радио", "что поиграть", "настроение" }

local function is_radio_query(q)
  local n = norm(q)
  if n == "" then return true end
  for _, w in ipairs(RADIO_WORDS) do
    if n:find(w, 1, true) then return true end
  end
  return false
end

local PLAY_VERBS = { "включи ", "поставь ", "запусти ", "сыграй ", "играй ", "продолжи ", "пожалуйста " }
local SPIDE_WORDS = {
  "на спидемьюзик", "на спиди", "на спайди", "на спиде", "на спайде",
  "через спиди", "через спайди", "через спиде",
  "во спиде", "в спиде", "спидемьюзик",
  "спиди", "спайди", "спиде", "спайде", "спайд", "спид",
  "spidemusic", "spide",
}

local function clean_play_query(q)
  local n = norm(q)
  local changed = true
  while changed do
    changed = false
    for _, w in ipairs(PLAY_VERBS) do
      if n:sub(1, #w) == w then
        n = trim(n:sub(#w + 1))
        changed = true
      end
    end
  end
  for _, w in ipairs(SPIDE_WORDS) do
    if n:find(w, 1, true) then
      n = n:gsub("%s+" .. w .. "%s*", " ")
      n = n:gsub("^" .. w .. "%s+", "")
    end
  end
  return trim(n:gsub("%s+", " "))
end

----------------------------------------------------------------------------
-- Жизненный цикл
----------------------------------------------------------------------------

function init()
  load_tokens()
  device_id = load_device()
  apply_settings(jarvis.settings)
  load_history()
  tg_load()
  jarvis.timers.every(500, on_tick)
  if trim(tokens.access) ~= "" then
    jarvis.status("Spide: готов")
  elseif trim(tg.poll_token) ~= "" and tg.attempts < TG_MAX_ATTEMPTS then
    -- вход через Telegram начат, но не подтверждён — продолжаем опрос
    tg.timer = jarvis.timers.every(TG_POLL_MS, tg_poll_once)
    jarvis.status("Spide: жду подтверждения в Telegram")
  elseif configured() then
    jarvis.status("Spide: вход…")
    jarvis.timers.after(1500, function()
      local ok = pcall(do_login)
      if ok then
        jarvis.status("Spide: вход выполнен")
      else
        jarvis.status("Spide: проверьте почту и пароль")
      end
    end)
  else
    jarvis.status("Spide: нажмите «Войти через Telegram»")
  end
end

function configure(s)
  local prev_email, prev_pass = cfg.email, cfg.password
  apply_settings(s)
  if configured() and (cfg.email ~= prev_email or cfg.password ~= prev_pass or trim(tokens.access) == "") then
    tokens.access, tokens.refresh = "", ""
    local ok, err = pcall(do_login)
    if ok then
      jarvis.status("Spide: вход выполнен")
      jarvis.log("Spide: вход выполнен для " .. (tokens.email ~= "" and tokens.email or cfg.email))
    else
      jarvis.status("Spide: ошибка входа")
      jarvis.log("Spide login: " .. strip_err(err))
    end
  elseif configured() then
    jarvis.status("Spide: готов")
  end
end

function stop()
  halt(false)
end

function volume(req)
  if jarvis.audio and type(req) == "table" and tonumber(req.v) then
    jarvis.audio.set_gain(tonumber(req.v))
  end
  return true
end

----------------------------------------------------------------------------
-- Контракт music()
----------------------------------------------------------------------------

function music(req)
  req = type(req) == "table" and req or {}
  local op = trim(req.op)
  local args = type(req.args) == "table" and req.args or {}

  if op == "state" then
    return ok_reply(remote_state())
  elseif op == "snapshot" then
    ensure_liked(false)
    return ok_reply(build_snapshot())
  elseif op == "play" then
    local q = trim(args.query)
    if q == "" or args.autoplay == true then
      return ok_reply(start_radio(args.shuffle == true))
    end
    if is_liked_query(q) then
      return ok_reply(play_liked(args.shuffle == true, false, args.index))
    end
    if is_radio_query(q) then
      return ok_reply(start_radio(args.shuffle == true))
    end
    local query = clean_play_query(q)
    if query == "" then
      return ok_reply(start_radio(args.shuffle == true))
    end
    local tracks = api_search_tracks(query, 10, 0)
    if #tracks == 0 then
      error("Ничего не нашёл в Spide по запросу «" .. q .. "»")
    end
    local first = begin_batch(tracks, {
      replace = true, radio = false, playlist = false, shuffle = args.shuffle == true,
    })
    return ok_reply({ track = first, query = query })
  elseif op == "propose" then
    error("Не поддерживается")
  elseif op == "enqueue" then
    local q = trim(args.query)
    local id = trim(args.id)
    local tr = nil
    if id ~= "" then
      tr = api_track(id)
    elseif q ~= "" then
      local query = clean_play_query(q)
      local tracks = api_search_tracks(query, 5, 0)
      if #tracks == 0 then error("Не нашёл «" .. q .. "» в Spide") end
      tr = tracks[1]
    else
      error("Не указан трек для добавления в очередь")
    end
    if is_active() and state.track.ID ~= "" then
      state.queue[#state.queue + 1] = tr
    else
      begin_batch({ tr }, { replace = true })
    end
    return ok_reply(tr)
  elseif op == "play_id" then
    local id = trim(args.id)
    if id == "" then error("Не указан id трека") end
    local tr = api_track(id)
    local first = begin_batch({ tr }, { replace = true, radio = false, playlist = false })
    return ok_reply(first)
  elseif op == "play_liked" then
    return ok_reply(play_liked(args.shuffle == true, args.queue == true, args.index))
  elseif op == "play_playlist" then
    local id = trim(args.id)
    local shuffle = args.shuffle == true
    local queue_only = args.queue == true
    if id == "liked" then
      return ok_reply(play_liked(shuffle, queue_only, args.index))
    end
    local tracks, title
    if id == "chart" or id == "" then
      tracks = api_chart(50)
      title = "Чарт Spide"
      if #tracks == 0 then error("Чарт Spide пуст") end
    else
      local pid = id:match("^playlist:(.+)$") or id
      tracks, title = api_playlist_tracks(pid)
      if #tracks == 0 then error("В плейлисте нет треков") end
    end
    local rest, prefix = apply_index(tracks, args.index)
    local first, queued = begin_batch(rest, {
      replace = true, playlist = true, radio = false, shuffle = shuffle,
      queue_only = queue_only, prefix = prefix, title = title or "",
    })
    if queued then
      return ok_reply({ track = first, queued = true, title = title or "" })
    end
    return ok_reply({ track = first, title = title or "" })
  elseif op == "pause" then
    if is_playing() then
      halt(true)
    end
    return ok_reply(remote_state())
  elseif op == "resume" then
    if state.phase == "paused" and state.track.ID ~= "" then
      local tr = start_track(state.track, state.pos or 0)
      return ok_reply(tr)
    end
    return ok_reply(remote_state())
  elseif op == "resume_saved" then
    if state.track.ID ~= "" then
      return ok_reply(start_track(state.track, state.pos or 0))
    end
    if #state.history > 0 then
      return ok_reply(start_track(state.history[1], 0))
    end
    return ok_reply(start_radio(false))
  elseif op == "stop" then
    halt(false)
    return ok_reply(remote_state())
  elseif op == "next" then
    local ok, tr = pcall(advance_next)
    if ok and tr then
      return ok_reply("Включил «" .. tr.Title .. "».")
    end
    if not ok then error(strip_err(tr)) end
    return ok_reply("Остановлено.")
  elseif op == "related" then
    if state.track.ID ~= "" then
      local ok, list = pcall(api_similar, state.track.ID)
      if ok and type(list) == "table" and #list > 0 then
        local seen = { [state.track.ID] = true }
        for _, t in ipairs(state.queue) do seen[t.ID] = true end
        for _, t in ipairs(state.related) do seen[t.ID] = true end
        local fresh = {}
        for _, t in ipairs(list) do
          if not seen[t.ID] then
            seen[t.ID] = true
            fresh[#fresh + 1] = t
          end
          if #fresh >= 20 then break end
        end
        if #fresh > 0 then
          state.radio = true
          state.playlist = false
          local head = table.remove(fresh, 1)
          for _, t in ipairs(fresh) do state.related[#state.related + 1] = t end
          start_track(head, 0)
          return ok_reply(head)
        end
      end
    end
    return ok_reply(start_radio(false))
  elseif op == "prev" then
    if #state.prev_stack > 0 then
      local prev_tr = table.remove(state.prev_stack)
      start_track(prev_tr, 0)
      return ok_reply(prev_tr)
    end
    if is_active() and state.track.ID ~= "" then
      start_track(state.track, 0)
      return ok_reply(state.track)
    end
    error("Нет предыдущего трека")
  elseif op == "seek" then
    local delta = tonumber(args.delta) or 0
    local abs = args.abs == true
    if not is_active() or state.track.ID == "" then
      error("Сейчас ничего не играет")
    end
    local dur = state.dur > 0 and state.dur or (state.track.Duration or 0)
    local target = abs and delta or ((state.pos or 0) + delta)
    if target < 0 then target = 0 end
    if dur > 1 and target > dur - 1 then target = dur - 1 end
    local tr = start_track(state.track, target)
    return ok_reply(tr)
  elseif op == "like" then
    local id = trim(args.id)
    if id == "" then id = state.track.ID end
    if id == "" then error("Нет активного трека") end
    local liked = args.liked
    if liked == nil then
      liked = not (state.liked_ids[id] == true)
    end
    liked = (liked == true)
    api_set_like(id, liked)
    return ok_reply({ id = id, liked = liked })
  elseif op == "dislike" then
    local id = trim(args.id)
    if id == "" then id = state.track.ID end
    if id == "" then error("Нет активного трека") end
    api_set_like(id, false)
    local next_tr = nil
    if id == state.track.ID and is_playing() then
      local ok, tr = pcall(advance_next)
      if ok then next_tr = tr end
    end
    return ok_reply({ id = id, disliked = true, next = next_tr })
  elseif op == "radio" then
    local on = args.on
    if on == nil then on = not state.radio end
    state.radio = (on == true)
    if state.radio and not is_active() then
      return ok_reply(start_radio(false))
    end
    return ok_reply(state.radio)
  elseif op == "repeat" then
    local on = args.on
    if args.mode ~= nil then
      on = args.mode == "one"
    elseif on == nil then
      on = not state.is_repeat
    end
    state.repeat_all = args.mode == "all"
    state.is_repeat = on == true
    if not state.playlist and not state.repeat_all then state.played = {} end
    return ok_reply(state.is_repeat)
  elseif op == "search" then
    local q = trim(args.query)
    if q == "" then error("Пустой запрос") end
    local items = api_search_tracks(q, 20, 0)
    return ok_reply({ items = arr(items) })
  elseif op == "library" then
    local sections = {}
    local ok_l, _, liked_total = pcall(api_likes, 1, 0)
    local liked_count = (ok_l and tonumber(liked_total)) or 0
    if liked_count == 0 and state.liked_at > 0 then liked_count = state.liked_total end
    sections[#sections + 1] = { id = "liked", label = "Любимые треки", icon = "heart", kind = "playlist", count = liked_count }
    sections[#sections + 1] = { id = "chart", label = "Чарт Spide", icon = "list", kind = "playlist", count = 50 }
    local pls = {}
    local ok_p, plist = pcall(api_playlists)
    if ok_p and type(plist) == "table" then
      for _, p in ipairs(plist) do
        pls[#pls + 1] = p
        sections[#sections + 1] = {
          id = "playlist:" .. p.ID,
          label = p.Title,
          icon = "music",
          kind = "playlist",
          count = p.Count or 0,
        }
      end
    end
    return ok_reply({
      liked = liked_count > 0,
      liked_count = liked_count,
      sections = arr(sections),
      playlists = arr(pls),
      albums = arr({}),
      artists = arr({}),
    })
  elseif op == "playlist_items" or op == "playlist_tracks" then
    local id = trim(args.id)
    local tracks, title
    if id == "liked" then
      tracks = fetch_liked_tracks(150)
      title = "Любимые треки"
    elseif id == "chart" or id == "" then
      tracks = api_chart(50)
      title = "Чарт Spide"
    else
      local pid = id:match("^playlist:(.+)$") or id
      tracks, title = api_playlist_tracks(pid)
    end
    return ok_reply({ items = arr(tracks), tracks = arr(tracks), title = title or "" })
  elseif op == "queue_move" or op == "queue_remove" or op == "unqueue" or op == "queue_play" then
    local function locate(index, expected)
      local n = tonumber(index)
      if not n or n < 0 or n ~= math.floor(n) then error("Неверная позиция") end
      local list, pos = state.queue, n + 1
      if pos > #list and state.radio then
        list, pos = state.related, pos - #state.queue
      end
      local tr = list[pos]
      if not tr or (type(expected) == "string" and expected ~= tr.ID) then
        error("Очередь уже изменилась")
      end
      return list, pos, tr
    end
    local list, pos, tr = locate(args.index, args.expected)
    if op == "queue_move" then
      local dest, to = locate(args.to, args.target)
      table.remove(list, pos)
      if list == dest then
        table.insert(list, to, tr)
      else
        while #state.queue < args.to do
          table.insert(state.queue, table.remove(state.related, 1))
        end
        table.insert(state.queue, args.to + 1, tr)
      end
    else
      if op == "queue_play" then
        local previous = state.track
        start_track(tr, 0)
        if (state.playlist or state.repeat_all) and previous.ID ~= "" then
          state.played[#state.played + 1] = previous
        end
      end
      table.remove(list, pos)
      if op == "queue_play" then return ok_reply(tr) end
    end
    return ok_reply(build_snapshot())
  elseif op == "queue_clear" then
    state.queue = {}
    state.related = {}
    return ok_reply(build_snapshot())
  elseif op == "account" then
    local signed = trim(tokens.access) ~= "" or configured()
    return ok_reply({
      signed_in = signed,
      id = "spide",
      login = tokens.email ~= "" and tokens.email or cfg.email,
      display_name = tokens.name,
      has_plus = true,
      accounts = arr({ account_public() }),
      active_id = "spide",
    })
  elseif op == "accounts_list" then
    return ok_reply({
      accounts = arr({ account_public() }),
      active_id = "spide",
      default_account_id = "spide",
      active_account_id = "spide",
      playback_id = "spide",
      configured = configured(),
    })
  elseif op == "account_check" then
    local ok, err = pcall(function()
      if trim(tokens.access) == "" then do_login() end
      api("GET", "/library/likes?limit=1", nil, 9000)
    end)
    local who = tokens.email ~= "" and tokens.email or cfg.email
    if ok then
      return ok_reply({
        account = account_public(),
        message = "Spide подключён: " .. who .. ".",
        accounts = arr({ account_public() }),
      })
    end
    return ok_reply({
      account = account_public(),
      message = "Ошибка входа в Spide: " .. strip_err(err),
      accounts = arr({ account_public() }),
    })
  elseif op == "account_wave" then
    return ok_reply(start_radio(true))
  elseif op:match("^account") then
    return ok_reply({
      accounts = arr({ account_public() }),
      active_id = "spide",
      default_account_id = "spide",
      active_account_id = "spide",
      playback_id = "spide",
      configured = configured(),
    })
  end
  error("Операция не поддерживается: " .. op)
end

----------------------------------------------------------------------------
-- Голосовые команды
----------------------------------------------------------------------------

-- Слова, после которых фраза точно не про музыку (умный дом и техника),
-- чтобы наш плагин не перехватывал «включи свет» и подобное.
local HOME_WORDS = {
  "свет", "ламп", "розетк", "пылесос", "телевизор", "кондиционер", "обогрев",
  "вентилятор", "жалюзи", "штор", "замок", "двер", "видеокамер", "камеру",
  "уборк", "стираль", "посудомоеч", "холодильник", "микроволнов", "чайник",
  "кофемашин", "музыку на кухне", "громкость", "яркост", "температур",
}

local function looks_like_home(n)
  for _, w in ipairs(HOME_WORDS) do
    if n:find(w, 1, true) then return true end
  end
  return false
end

function command(text, ctx)
  local n = norm(text)
  if n == "" then return nil end

  local has_play = false
  for _, v in ipairs({ "включи", "поставь", "запусти", "сыграй", "играй", "продолжи" }) do
    if n:find(v, 1, true) then has_play = true break end
  end

  local mentions = n:find("спид", 1, true) ~= nil
    or n:find("спайд", 1, true) ~= nil
    or n:find("spide", 1, true) ~= nil

  if not mentions then
    -- Без упоминания Spide берём музыку на себя: мы единственный провайдер
    -- музыки на колонке. Но команды умного дома отдаём ядру.
    if not has_play or looks_like_home(n) then return nil end
  end

  if has_play then
    local shuffle = n:find("перемеш", 1, true) ~= nil
    local ok, res = pcall(function()
      local q = clean_play_query(text)
      if is_liked_query(q) then
        return play_liked(shuffle, false)
      end
      if q == "" or is_radio_query(q) then
        return start_radio(shuffle)
      end
      local tracks = api_search_tracks(q, 10, 0)
      if #tracks == 0 then
        error("Ничего не нашёл в Spide по запросу «" .. q .. "»")
      end
      local first = begin_batch(tracks, { replace = true, shuffle = shuffle })
      return { track = first }
    end)
    if not ok then
      return "Ошибка Spide: " .. strip_err(res)
    end
    local tr = res and res.track
    if tr and trim(tr.Title) ~= "" then
      local artist = tr.Author ~= "" and (tr.Author .. " — ") or ""
      return "Включил: " .. artist .. tr.Title .. "."
    end
    return "Включил."
  end
  return nil
end

----------------------------------------------------------------------------
-- Кнопки карточки в панели
----------------------------------------------------------------------------

function panel_action(req)
  req = type(req) == "table" and req or {}
  local action = trim(req.action)
  if action == "check" then
    local ok, err = pcall(function()
      if trim(tokens.access) == "" then do_login() end
      api("GET", "/library/likes?limit=1", nil, 9000)
    end)
    if ok then
      ensure_liked(true)
      local who = tokens.email ~= "" and tokens.email or cfg.email
      return { message = "Spide подключён: " .. who .. "." }
    end
    return { message = "Ошибка входа: " .. strip_err(err) }
  elseif action == "relogin" then
    tokens.access, tokens.refresh = "", ""
    save_tokens()
    local ok, err = pcall(do_login)
    if ok then
      ensure_liked(true)
      local who = tokens.email ~= "" and tokens.email or cfg.email
      return { message = "Вход выполнен: " .. who .. "." }
    end
    return { message = "Ошибка: " .. strip_err(err) }
  elseif action == "tglogin" then
    local ok, link = pcall(tg_start)
    if ok then
      return { message = "Откройте в Telegram и нажмите Start: " .. link .. "  (ссылка живёт 10 минут)" }
    end
    return { message = "Ошибка: " .. strip_err(link) }
  elseif action == "tgcheck" then
    if trim(tg.poll_token) == "" then
      if trim(tokens.access) ~= "" then
        return { message = "Уже вошли: " .. (tokens.email ~= "" and tokens.email or "аккаунт Spide") .. "." }
      end
      return { message = "Сначала нажмите «Войти через Telegram»." }
    end
    tg.attempts = 0
    tg_poll_once()
    if trim(tokens.access) ~= "" then
      return { message = "Вход выполнен: " .. (tokens.email ~= "" and tokens.email or "аккаунт Spide") .. "." }
    end
    return { message = "Жду подтверждения: откройте ссылку и нажмите Start в Telegram." }
  elseif action == "diag" then
    -- Read-only диагностика источников (без воспроизведения).
    local out = {}
    local ok1, likes = pcall(api, "GET", "/library/likes?limit=1", nil, 9000)
    local yid = ""
    if ok1 and type(likes) == "table" and type(likes.tracks) == "table" and type(likes.tracks[1]) == "table" then
      local t = likes.tracks[1]
      local td = type(t.trackData) == "table" and t.trackData or {}
      yid = value_id_str(t.trackId or td.id)
    end
    out[#out + 1] = "likes=" .. (ok1 and ("ok id=" .. yid) or ("ERR " .. strip_err(likes)))
    if yid ~= "" then
      local ok2, di = pcall(api, "GET", "/yandex/tracks/" .. enc(yid) .. "/download-info", nil, 9000)
      if ok2 and type(di) == "table" and type(di.result) == "table" and type(di.result[1]) == "table" then
        local bits = {}
        for _, e in ipairs(di.result) do
          bits[#bits + 1] = tostring(e.bitrateInKbps or "?")
        end
        out[#out + 1] = "dlinfo=ok n=" .. tostring(#di.result) .. " bits=" .. table.concat(bits, ",")
      else
        out[#out + 1] = "dlinfo=" .. (ok2 and ("ok " .. tostring(jarvis.json.encode(di):sub(1, 180))) or ("ERR " .. strip_err(di)))
      end
      local ok3, fi = pcall(api, "GET", "/yandex/get-file-info?trackId=" .. enc(yid) .. "&quality=mp3&codecs=mp3&transports=https", nil, 9000)
      local s3 = ok3 and ("ok " .. tostring(jarvis.json.encode(fi):sub(1, 240))) or ("ERR " .. strip_err(fi))
      out[#out + 1] = "fileinfo=" .. s3
      -- Может ли у Spide быть готовый stream-эндпоинт для яндекс-треков?
      local p1 = "/yandex/tracks/" .. enc(yid) .. "/stream?quality=MP3_320&purpose=download"
      local okA, rA = pcall(api, "GET", p1, nil, 9000)
      out[#out + 1] = "ystream=" .. (okA and ("ok " .. tostring(jarvis.json.encode(rA):sub(1, 200))) or ("ERR " .. strip_err(rA)))
      local okB, rB = pcall(api, "GET", "/yandex/tracks/" .. enc(yid) .. "/stream", nil, 9000)
      out[#out + 1] = "ystream2=" .. (okB and ("ok " .. tostring(jarvis.json.encode(rB):sub(1, 200))) or ("ERR " .. strip_err(rB)))
    end
    local ok4, se = pcall(api, "GET", "/yandex/search?text=test&type=track&page=1&pageSize=2", nil, 9000)
    out[#out + 1] = "ysearch=" .. (ok4 and "ok" or ("ERR " .. strip_err(se)))
    return { message = table.concat(out, " | ") }
  elseif action == "diagurl" or action == "diagurl2" or action == "diagurl3" then
    -- Возвращает ссылку потока первого лайкнутого яндекс-трека по частям.
    local ok1, likes = pcall(api, "GET", "/library/likes?limit=1", nil, 9000)
    if not ok1 or type(likes) ~= "table" or type(likes.tracks) ~= "table" or type(likes.tracks[1]) ~= "table" then
      return { message = "likes ERR: " .. strip_err(likes) }
    end
    local t = likes.tracks[1]
    local td = type(t.trackData) == "table" and t.trackData or {}
    local yid = value_id_str(t.trackId or td.id)
    local ok2, di = pcall(api, "GET", "/yandex/tracks/" .. enc(yid) .. "/download-info", nil, 9000)
    if not ok2 or type(di) ~= "table" or type(di.result) ~= "table" or type(di.result[1]) ~= "table" then
      return { message = "dlinfo ERR: " .. strip_err(di) }
    end
    local url = trim(di.result[1].downloadInfoUrl)
    local okf, res = pcall(jarvis.fetch, url, { method = "GET", timeout_ms = 9000 })
    if not okf or type(res) ~= "table" or not res.ok then
      return { message = "xml ERR " .. strip_err(res or (type(res) == "table" and ("HTTP " .. tostring(res.status)))) }
    end
    local xml = tostring(res.body or "")
    local host = xml:match("<host>(.-)</host>") or ""
    local path = xml:match("<path>(.-)</path>") or ""
    local ts = xml:match("<ts>(.-)</ts>") or ""
    local s = xml:match("<s>(.-)</s>") or xml:match("<sig>(.-)</sig>") or ""
    local out = "s=" .. s:sub(1, 10) .. " ts=" .. ts .. " pathlen=" .. tostring(#path)
    if host == "" or path == "" or ts == "" or s == "" then
      return { message = out .. " | неполный XML" }
    end
    local cands = {
      "https://" .. host .. "/get-mp3/" .. s .. "/" .. ts .. path,
      "https://" .. host .. "/get-mp3/" .. s .. "/" .. ts .. "/" .. path,
    }
    local u = cands[1]
    local n = math.max(1, math.ceil(#u / 3))
    local which = 1
    if action == "diagurl2" then which = 2 end
    if action == "diagurl3" then which = 3 end
    local chunk = u:sub((which - 1) * n + 1, which * n)
    return { message = "part" .. which .. " len=" .. #u .. " " .. chunk }
  elseif action == "diagfi" then
    -- Перебор параметров get-file-info (read-only).
    local ok1, likes = pcall(api, "GET", "/library/likes?limit=1", nil, 9000)
    if not ok1 or type(likes) ~= "table" or type(likes.tracks) ~= "table" or type(likes.tracks[1]) ~= "table" then
      return { message = "likes ERR: " .. strip_err(likes) }
    end
    local t = likes.tracks[1]
    local td = type(t.trackData) == "table" and t.trackData or {}
    local yid = value_id_str(t.trackId or td.id)
    local tries = {
      "quality=basic&codecs=mp3&transports=raw",
      "quality=ultra&codecs=mp3&transports=raw",
      "quality=high&codecs=aac-mp4,aac,mp3&transports=raw",
      "quality=basic&codecs=aac-mp4,aac,mp3&transports=raw",
      "quality=high&codecs=mp3&transports=raw,http",
      "quality=high&codecs=mp3&transports=progressive",
    }
    local out = "id=" .. yid
    for i, q in ipairs(tries) do
      local ok, r = pcall(api, "GET", "/yandex/get-file-info?trackId=" .. enc(yid) .. "&" .. q, nil, 8000)
      if ok then
        local di = type(r) == "table" and type(r.result) == "table" and r.result.downloadInfo or nil
        local urls = di and type(di.urls) == "table" and di.urls or {}
        local u0 = trim(urls[1])
        out = out .. " | t" .. i .. "=OK tail=" .. u0:sub(-40)
      else
        out = out .. " | t" .. i .. "=" .. strip_err(r):sub(0, 34)
      end
    end
    return { message = out }
  elseif action == "diagx" then
    -- Проверка обходных путей для mp3: прокси /yandex/media и наличие трека в spotify.
    local ok1, likes = pcall(api, "GET", "/library/likes?limit=1", nil, 9000)
    if not ok1 or type(likes) ~= "table" or type(likes.tracks) ~= "table" or type(likes.tracks[1]) ~= "table" then
      return { message = "likes ERR: " .. strip_err(likes) }
    end
    local t = likes.tracks[1]
    local td = type(t.trackData) == "table" and t.trackData or {}
    local yid = value_id_str(t.trackId or td.id)
    local title = trim(td.title)
    local artist = trim(td.artist)
    local out = title .. " — " .. artist
    -- 1) прокси /yandex/media?url=<стрим-ссылка>
    local okf, fi = pcall(api, "GET", "/yandex/get-file-info?trackId=" .. enc(yid) .. "&quality=high&codecs=mp3&transports=raw", nil, 8000)
    local strm = ""
    if okf and type(fi) == "table" and type(fi.result) == "table" and type(fi.result.downloadInfo) == "table" then
      local urls = fi.result.downloadInfo.urls
      if type(urls) == "table" then strm = trim(urls[1]) end
    end
    if strm ~= "" then
      local okm, rm = pcall(api, "GET", "/yandex/media?url=" .. enc(strm), nil, 9000)
      if okm then
        out = out .. " | media=OK " .. tostring(jarvis.json.encode(rm):sub(1, 120))
      else
        out = out .. " | media=" .. strip_err(rm):sub(0, 44)
      end
    else
      out = out .. " | стрим-ссылка пуста"
    end
    -- 2) есть ли трек в spotify-поиске
    local oks, sr = pcall(api, "GET", "/spotify/search?type=tracks&q=" .. enc(artist .. " " .. title) .. "&limit=3", nil, 9000)
    if oks and type(sr) == "table" and type(sr.collection) == "table" and type(sr.collection[1]) == "table" then
      local c = sr.collection[1]
      out = out .. " | spotify=" .. trim(c.title):sub(1, 40)
    else
      out = out .. " | spotify=нет"
    end
    return { message = out }
  elseif action == "diagplay" then
    -- Проверка цепочки «яндекс-лайк -> spotify-версия -> mp3-ссылка» без игры.
    local ok1, likes = pcall(api, "GET", "/library/likes?limit=1", nil, 9000)
    if not ok1 or type(likes) ~= "table" or type(likes.tracks) ~= "table" or type(likes.tracks[1]) ~= "table" then
      return { message = "likes ERR: " .. strip_err(likes) }
    end
    local list = parse_wrapped({ likes.tracks[1] })
    local t = list[1]
    if not t then return { message = "трек не разобрался" } end
    local before = t.Title .. " — " .. t.Author
    local ok2, url = pcall(resolve_stream_url, t.ID, t)
    if not ok2 then return { message = "resolve ERR: " .. strip_err(url) } end
    local _, rawid = source_of(t.ID)
    local qq = cfg.quality:find("128", 1, true) and "MP3_128" or "MP3_320"
    local out = "«" .. before:sub(1, 40) .. "» -> " .. trim(t.ID)
    for _, purpose in ipairs({ "play", "download" }) do
      local pth = "/spotify/tracks/" .. enc(rawid) .. "/stream?quality=" .. qq .. "&purpose=" .. purpose
      local okd, u = pcall(stream_url_free, pth)
      if not okd then
        out = out .. " | " .. purpose .. "=ERR " .. strip_err(u):sub(1, 40)
      else
        local ok3, fr = pcall(jarvis.fetch, u, {
          method = "GET", timeout_ms = 9000, response_encoding = "base64",
        })
        local st = ok3 and type(fr) == "table" and ("st=" .. tostring(fr.status)
          .. " b64=" .. tostring((fr.body_base64 or ""):sub(1, 12)))
          or ("fetchE=" .. tostring(fr):gsub("%s+", " "):sub(1, 50))
        out = out .. " | " .. purpose .. " " .. st
      end
    end
    return { message = out }
  elseif action == "diaghead" then
    -- Какие заголовки нужны самой ссылке потока (read-only).
    local ok1, likes = pcall(api, "GET", "/library/likes?limit=1", nil, 9000)
    if not ok1 or type(likes) ~= "table" or type(likes.tracks) ~= "table" or type(likes.tracks[1]) ~= "table" then
      return { message = "likes ERR: " .. strip_err(likes) }
    end
    local list = parse_wrapped({ likes.tracks[1] })
    local t = list[1]
    if not t then return { message = "трек не разобрался" } end
    local ok2, url = pcall(resolve_stream_url, t.ID, t)
    if not ok2 then return { message = "resolve ERR: " .. strip_err(url) } end
    local tries = {
      { "dev", { ["X-Device-Id"] = device_id } },
      { "auth", { ["X-Device-Id"] = device_id, ["Authorization"] = "Bearer " .. tokens.access } },
      { "app", { ["X-Device-Id"] = device_id, ["X-App-Version"] = "810", ["X-App-Version-Name"] = "8.10",
                 ["User-Agent"] = "Spide/8.10" } },
    }
    local out = "dev=" .. tostring(device_id ~= "")
    for _, tr in ipairs(tries) do
      local ok3, fr = pcall(jarvis.fetch, url, {
        method = "GET", headers = tr[2], timeout_ms = 8000, response_encoding = "base64",
      })
      if ok3 and type(fr) == "table" then
        out = out .. " | " .. tr[1] .. "=" .. tostring(fr.status)
      else
        out = out .. " | " .. tr[1] .. "E=" .. tostring(fr):gsub("%s+", " "):sub(1, 40)
      end
    end
    return { message = out }
  elseif action == "diagresp" then
    -- Полный ответ стрим-эндпоинта + проверка, не работает ли device-id параметром URL.
    local ok1, likes = pcall(api, "GET", "/library/likes?limit=1", nil, 9000)
    if not ok1 or type(likes) ~= "table" or type(likes.tracks) ~= "table" or type(likes.tracks[1]) ~= "table" then
      return { message = "likes ERR: " .. strip_err(likes) }
    end
    local list = parse_wrapped({ likes.tracks[1] })
    local t = list[1]
    if not t then return { message = "трек не разобрался" } end
    local okr, url = pcall(resolve_stream_url, t.ID, t)
    if not okr then return { message = "resolve ERR: " .. strip_err(url) } end
    local _, rawid = source_of(t.ID)
    local ok, d = pcall(api, "GET",
      "/spotify/tracks/" .. enc(rawid) .. "/stream?quality=MP3_128&purpose=play", nil, 9000)
    if not ok then return { message = "stream ERR: " .. strip_err(d) } end
    local u = type(d) == "table" and trim(d.url) or ""
    local out = "resp=" .. jarvis.json.encode(d)
    if u ~= "" then
      local ok2, fr = pcall(jarvis.fetch, u .. "&deviceId=" .. enc(device_id), {
        method = "GET", timeout_ms = 8000, response_encoding = "base64",
      })
      out = out .. " | q=" .. (ok2 and type(fr) == "table" and tostring(fr.status) or "E")
    end
    return { message = out }
  elseif action == "diagproxy" then
    -- Есть ли у Spide прокси, отдающий аудио без заголовка X-Device-Id.
    local ok1, likes = pcall(api, "GET", "/library/likes?limit=1", nil, 9000)
    if not ok1 or type(likes) ~= "table" or type(likes.tracks) ~= "table" or type(likes.tracks[1]) ~= "table" then
      return { message = "likes ERR: " .. strip_err(likes) }
    end
    local list = parse_wrapped({ likes.tracks[1] })
    local t = list[1]
    if not t then return { message = "трек не разобрался" } end
    local okr, url = pcall(resolve_stream_url, t.ID, t)
    if not okr then return { message = "resolve ERR: " .. strip_err(url) } end
    local probes = {
      "/spotify/media?url=" .. enc(url),
      "/spotify/media?id=" .. enc(t.ID) .. "&q=MP3_128",
      "/media?url=" .. enc(url),
      "/spotify/stream/proxy?url=" .. enc(url),
      "/spotify/download?url=" .. enc(url),
    }
    local out = ""
    for i, p in ipairs(probes) do
      local h = base_headers()
      h["Authorization"] = "Bearer " .. tokens.access
      local ok2, r = pcall(jarvis.fetch, API_BASE .. p, {
        method = "GET", headers = h, timeout_ms = 7000, response_encoding = "base64",
      })
      if ok2 and type(r) == "table" then
        out = out .. " | p" .. i .. "=" .. tostring(r.status)
          .. " " .. tostring((r.body_base64 or ""):sub(1, 14))
      else
        out = out .. " | p" .. i .. "E=" .. tostring(r):gsub("%s+", " "):sub(1, 40)
      end
    end
    return { message = out }
  elseif action == "diagping" then
    -- Доступен ли прокси потока с колонки (и вообще ли работает LAN).
    local p = trim(cfg.proxy)
    local out = "proxy=" .. p
    local ok, r = pcall(jarvis.fetch, p .. "/", { method = "GET", timeout_ms = 4000 })
    if ok and type(r) == "table" then
      out = out .. " st=" .. tostring(r.status)
    else
      out = out .. " ERR=" .. tostring(r):gsub("%s+", " "):sub(1, 60)
    end
    local ok2, r2 = pcall(jarvis.fetch, "http://192.168.0.121:8080/", { method = "GET", timeout_ms = 4000 })
    if ok2 and type(r2) == "table" then
      out = out .. " | self st=" .. tostring(r2.status)
    else
      out = out .. " | self ERR=" .. tostring(r2):gsub("%s+", " "):sub(1, 60)
    end
    return { message = out }
  elseif action == "diagvoice" then
    -- Как разбираются голосовые фразы (без воспроизведения).
    local samples = {
      "Алиса, включи на спайди Мазелов в пряничном домике",
      "включи на спиди мазелов в пряничном домике",
      "Алиса, включи спиде дайвер",
      "включи мои лайки",
      "включи свет в комнате",
    }
    local out = {}
    for _, s in ipairs(samples) do
      local n = norm(s)
      local has_play = false
      for _, v in ipairs({ "включи", "поставь", "запусти", "сыграй", "играй", "продолжи" }) do
        if n:find(v, 1, true) then has_play = true break end
      end
      local mentions = n:find("спид", 1, true) ~= nil or n:find("спайд", 1, true) ~= nil
        or n:find("spide", 1, true) ~= nil
      local home = looks_like_home(n)
      out[#out + 1] = "[" .. (has_play and "+" or "-") .. (mentions and "+M" or "")
        .. (home and "+H" or "") .. "] q='" .. clean_play_query(s) .. "'"
    end
    return { message = table.concat(out, " | "):sub(1, 480) }
  elseif action == "diagfree" then
    -- Автономность: работает ли ссылка потока без X-Device-Id вовсе.
    local ok0, likes = pcall(api, "GET", "/library/likes?limit=1", nil, 9000)
    if not ok0 or type(likes) ~= "table" or type(likes.tracks) ~= "table" or type(likes.tracks[1]) ~= "table" then
      return { message = "likes ERR: " .. strip_err(likes) }
    end
    local list = parse_wrapped({ likes.tracks[1] })
    local t = list[1]
    if not t then return { message = "трек не разобрался" } end
    local _, rawid = source_of(t.ID)
    local qq = cfg.quality:find("128", 1, true) and "MP3_128" or "MP3_320"
    local path = "/spotify/tracks/" .. enc(rawid) .. "/stream?quality=" .. qq
    local out = ""
    local function probe(label, hdr_dev, purpose, fetch_mode)
      local h = base_headers()
      h["Authorization"] = "Bearer " .. tokens.access
      if hdr_dev == false then h["X-Device-Id"] = nil end
      local p = path .. "&purpose=" .. purpose
      local ok, res = pcall(raw_http, "GET", API_BASE .. p, h, nil, 9000)
      local u = ok and type(res) == "table" and trim((decode_body(res) or {}).url or "") or ""
      if u == "" then
        out = out .. " | " .. label .. "=issue" .. (ok and tostring(res.status) or "E")
        return
      end
      local fh = nil
      if fetch_mode == "dev" then fh = { ["X-Device-Id"] = device_id } end
      local ok2, fr = pcall(jarvis.fetch, u, {
        method = "GET", headers = fh, timeout_ms = 8000, response_encoding = "base64",
      })
      local st = ok2 and type(fr) == "table"
        and (tostring(fr.status) .. tostring((fr.body_base64 or ""):sub(1, 4)))
        or "E"
      out = out .. " | " .. label .. "=" .. st
    end
    probe("playNoHdrIssued", false, "play", "none")
    probe("dlNoHdrIssued", false, "download", "none")
    probe("dlIssuedFetchDev", true, "download", "dev")
    probe("dlIssuedFetchNone", true, "download", "none")
    return { message = out }
  elseif action == "diagyt" then
    -- Работает ли стрим YouTube без заголовка X-Device-Id (автономный путь).
    local ok1, sr = pcall(api, "GET",
      "/youtube/search?type=tracks&q=" .. enc("ричард маркс right here waiting") .. "&limit=3", nil, 9000)
    if not ok1 then return { message = "yt search ERR: " .. strip_err(sr) } end
    local tracks = parse_collection(sr)
    if #tracks == 0 then return { message = "yt search пуст" } end
    local t = tracks[1]
    local _, yid = source_of(t.ID)
    local out = "yt=" .. trim(t.ID)
    local tries = {
      { "f=MP3_320&p=play", "/youtube/tracks/" .. enc(yid) .. "/stream?format=MP3_320&purpose=play" },
      { "f=mp3&p=play", "/youtube/tracks/" .. enc(yid) .. "/stream?format=mp3&purpose=play" },
      { "f=MP3_320", "/youtube/tracks/" .. enc(yid) .. "/stream?format=MP3_320" },
      { "f=hls&p=play", "/youtube/tracks/" .. enc(yid) .. "/stream?format=hls&purpose=play" },
      { "f=best", "/youtube/tracks/" .. enc(yid) .. "/stream?format=best" },
    }
    local first_url = ""
    for _, tr in ipairs(tries) do
      local ok2, d = pcall(api, "GET", tr[2], nil, 7000)
      local u = ok2 and type(d) == "table" and trim(d.url) or ""
      if u ~= "" then
        if first_url == "" then first_url = u end
        local ok3, fr = pcall(jarvis.fetch, u, {
          method = "GET", timeout_ms = 9000, response_encoding = "base64",
        })
        local st = ok3 and type(fr) == "table"
          and (tostring(fr.status) .. " " .. tostring((fr.body_base64 or ""):sub(1, 12)))
          or ("E:" .. tostring(fr):gsub("%s+", " "):sub(1, 36))
        out = out .. " | " .. tr[1] .. "=" .. st
      else
        out = out .. " | " .. tr[1] .. "=" .. strip_err(d):sub(0, 34)
      end
    end
    if first_url ~= "" then
      local ok4, m = pcall(api, "GET", "/youtube/media?url=" .. enc(first_url), nil, 8000)
      out = out .. " | media=" .. (ok4 and tostring(jarvis.json.encode(m):sub(1, 80))
        or strip_err(m):sub(0, 40))
    end
    return { message = out }
  elseif action == "help" then
    return { message = "Вход: кнопка «Войти через Telegram» — откройте ссылку в Telegram и нажмите Start (пароль не нужен). Можно также указать почту и пароль от Spide в настройках. Управление: «включи музыку на спиде», «пауза», «дальше»." }
  end
  error("Неизвестное действие карточки: " .. action)
end

return {
  init = init,
  configure = configure,
  stop = stop,
  music = music,
  volume = volume,
  command = command,
  panel_action = panel_action,
}
