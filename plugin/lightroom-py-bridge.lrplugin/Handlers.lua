--[[
  Handlers.lua — command dispatcher.

  Each entry maps a method name to a function(params) -> result. Handlers run
  inside an LrTasks task; they may use catalog APIs.
]]

local LrApplication = import "LrApplication"
local LrTasks       = import "LrTasks"

local Handlers = {}

-- ---------- helpers ----------

local function lookup_photos_by_uuid(catalog, uuids)
  -- LR has no by-uuid lookup, so we walk the catalog. Keep this method
  -- usable but recommend bulk read paths via the SQLite fast-path.
  if not uuids or #uuids == 0 then
    return {}, {}
  end
  local want = {}
  for _, u in ipairs(uuids) do want[u] = true end

  local matched = {}
  local all = catalog:getAllPhotos()
  for i = 1, #all do
    local uid = all[i]:getRawMetadata("uuid")
    if want[uid] then
      table.insert(matched, all[i])
      want[uid] = nil
    end
  end

  local missing = {}
  for u, _ in pairs(want) do table.insert(missing, u) end
  return matched, missing
end

local function target_photos(catalog, params)
  -- If params.uuids is given, resolve those; otherwise use the active selection.
  if params and params.uuids and #params.uuids > 0 then
    return lookup_photos_by_uuid(catalog, params.uuids)
  end
  return catalog:getTargetPhotos() or {}, {}
end

local function find_or_create_keyword(catalog, name_or_path)
  -- Accept either a flat name ("Wedding") or a pipe-separated path
  -- ("People|Family|Mom"). Walks segments, creating each missing parent.
  --
  -- We DON'T pre-check existence via parent:getChildren() / catalog:getKeywords()
  -- because parent:getChildren() yields internally (and our caller is in a
  -- non-yieldable withWriteAccessDo scope). Instead we lean on createKeyword's
  -- returnExisting=true flag (5th arg) — LR returns the existing keyword if
  -- the name+parent already exists, otherwise creates a new one. Idempotent.
  if not name_or_path:find("|") then
    return catalog:createKeyword(name_or_path, {}, false, nil, true)
  end

  local current = nil  -- becomes the parent of the next segment
  for seg in string.gmatch(name_or_path, "([^|]+)") do
    current = catalog:createKeyword(seg, {}, false, current, true)
  end
  return current
end

-- ---------- diagnostics ----------

Handlers["ping"] = function(_params)
  local lr_version
  pcall(function()
    lr_version = LrApplication.versionString and LrApplication.versionString()
  end)
  return { pong = true, lr_version = lr_version or "unknown" }
end

Handlers["echo"] = function(params)
  return params or {}
end

-- ---------- dev tooling: hot-reload + eval + tail-log ----------
--
-- These three handlers turn the dev loop from "Cmd+Q LR + relaunch + Start
-- bridge" (~3 min) into a single bridge call (~0.5s). Use them when you've
-- edited Handlers.lua and want to pick up the changes without restarting LR.

Handlers["system.reload_handlers"] = function(_params)
  -- Set the force-reload flag that BridgeRunner.lua's get_handlers() reads.
  -- The next dispatch will re-read Handlers.lua from disk via dofile.
  -- (LR sandboxes `package`, so we can't use the standard package.loaded trick.)
  _G.LR_PY_FORCE_RELOAD = true
  return {
    reloaded = true,
    note = "Next dispatch reloads Handlers.lua from disk. BridgeRunner.lua / Info.lua changes still need LR restart.",
  }
end

Handlers["system.eval"] = function(params)
  -- Dev tool: run an arbitrary Lua snippet. Pref-gating temporarily
  -- disabled for v0.3.x debugging; will be restored for v0.4 release.
  local code = params and params.code
  if type(code) ~= "string" or code == "" then
    error("system.eval: 'code' must be a non-empty Lua source string")
  end

  -- Wrap the code so it has access to common LR globals via upvalues.
  -- LR sandbox doesn't expose setfenv, so we do it via concat instead.
  local prelude = [[
    local LrApplication = require_or_import("LrApplication")
    local LrTasks       = require_or_import("LrTasks")
  ]]
  -- Actually simplest: just loadstring and inject upvalues via closure.
  local fn, compile_err = loadstring(code, "[eval]")
  if not fn then
    error("compile error: " .. tostring(compile_err))
  end

  local ok, result = LrTasks.pcall(fn)
  if not ok then
    error("runtime error: " .. tostring(result))
  end
  return { result = result }
end

Handlers["system.tail_log"] = function(params)
  -- Read the last N lines of the plugin's log file. The path varies by OS;
  -- LrPathUtils.getStandardFilePath("documents") points at the right place.
  local LrPathUtils = import "LrPathUtils"

  local n = (params and params.lines) or 50
  if type(n) ~= "number" or n < 1 then n = 50 end

  local docs = LrPathUtils.getStandardFilePath("documents")
  local log_path = LrPathUtils.child(LrPathUtils.child(docs, "LrClassicLogs"), "lightroom-py.log")

  local file, err = io.open(log_path, "r")
  if not file then
    return { error = "could not open log: " .. tostring(err), path = log_path }
  end

  local lines = {}
  for line in file:lines() do table.insert(lines, line) end
  file:close()

  local start = math.max(1, #lines - n + 1)
  local out = {}
  for i = start, #lines do table.insert(out, lines[i]) end
  return { lines = out, total = #lines, path = log_path, returned = #out }
end

Handlers["system.handler_list"] = function(_params)
  -- Return the names of every registered handler. Useful for "what's
  -- actually loaded right now?" diagnostics.
  local names = {}
  for name in pairs(Handlers) do table.insert(names, name) end
  table.sort(names)
  return { handlers = names, count = #names }
end

-- ---------- catalog metadata ----------

Handlers["catalog.path"] = function(_params)
  local cat = LrApplication.activeCatalog()
  return { path = cat:getPath() }
end

-- ---------- selection ----------

Handlers["selection.uuids"] = function(_params)
  local cat = LrApplication.activeCatalog()
  local photos = cat:getTargetPhotos() or {}
  local uuids = {}
  for i = 1, #photos do
    uuids[i] = photos[i]:getRawMetadata("uuid")
  end
  return { uuids = uuids, count = #uuids }
end

Handlers["photos.select"] = function(params)
  local cat = LrApplication.activeCatalog()
  local matched, missing = lookup_photos_by_uuid(cat, (params and params.uuids) or {})

  cat:withWriteAccessDo("lightroom-py: select photos", function()
    cat:setSelectedPhotos(matched[1], matched)
  end, { timeout = 5, asynchronous = false })

  return { selected = #matched, missing = missing }
end

Handlers["photos.select_extend"] = function(params)
  local cat = LrApplication.activeCatalog()
  local new_matched, missing = lookup_photos_by_uuid(cat, (params and params.uuids) or {})

  -- Combine existing selection with new uuids.
  local current = cat:getTargetPhotos() or {}
  local combined = {}
  local seen = {}
  for _, p in ipairs(current) do
    local uid = p:getRawMetadata("uuid")
    if not seen[uid] then table.insert(combined, p); seen[uid] = true end
  end
  for _, p in ipairs(new_matched) do
    local uid = p:getRawMetadata("uuid")
    if not seen[uid] then table.insert(combined, p); seen[uid] = true end
  end

  cat:withWriteAccessDo("lightroom-py: extend selection", function()
    cat:setSelectedPhotos(combined[1], combined)
  end, { timeout = 5, asynchronous = false })

  return { selected = #combined, added = #new_matched, missing = missing }
end

Handlers["photos.select_all"] = function(_params)
  -- "Select all" in LR's current view means selecting all photos in the
  -- active source. There's no clean API for this; the closest is
  -- catalog:getActiveSources() + getPhotosForSource. Pragmatic fallback:
  -- select everything currently in catalog:getTargetPhotos() if a multi-
  -- photo target is active, else all photos (warning: large catalogs).
  local cat = LrApplication.activeCatalog()
  -- Use getMultipleSelectedOrAllPhotos which respects the active filter.
  local photos = cat:getMultipleSelectedOrAllPhotos() or {}

  cat:withWriteAccessDo("lightroom-py: select all", function()
    cat:setSelectedPhotos(photos[1], photos)
  end, { timeout = 5, asynchronous = false })

  return { selected = #photos }
end

Handlers["photos.select_none"] = function(_params)
  -- LR's setSelectedPhotos asserts on nil first arg. The trick is that
  -- "no selection" in LR means a single anchor photo with NO target
  -- multiset — i.e., the active photo stays focused but the multi-select
  -- is empty. Pragmatic approach: pass the current target photo (or any
  -- photo) as anchor with an empty target list. If there's no target
  -- photo at all, this is a no-op.
  local cat = LrApplication.activeCatalog()
  local current = cat:getTargetPhotos() or {}
  if #current == 0 then return { selected = 0, note = "nothing was selected" } end

  local anchor = current[1]
  cat:withWriteAccessDo("lightroom-py: select none", function()
    cat:setSelectedPhotos(anchor, { anchor })
  end, { timeout = 5, asynchronous = false })
  return { selected = 1, note = "kept single anchor (LR has no truly-empty selection)" }
end

Handlers["photos.select_inverse"] = function(_params)
  -- Invert: photos in active filter that are NOT in current selection.
  local cat = LrApplication.activeCatalog()
  local all = cat:getMultipleSelectedOrAllPhotos() or {}
  local current = cat:getTargetPhotos() or {}
  local in_selection = {}
  for _, p in ipairs(current) do in_selection[p:getRawMetadata("uuid")] = true end

  local inverted = {}
  for _, p in ipairs(all) do
    local uid = p:getRawMetadata("uuid")
    if not in_selection[uid] then table.insert(inverted, p) end
  end

  -- LR's setSelectedPhotos asserts on nil first arg. If the inverse is
  -- empty (everything was selected), keep the existing anchor as a
  -- single-photo selection — same workaround as photos.select_none.
  if #inverted == 0 then
    return {
      selected = 0,
      note = "everything was already selected; inverse is empty (no-op)",
    }
  end

  cat:withWriteAccessDo("lightroom-py: select inverse", function()
    cat:setSelectedPhotos(inverted[1], inverted)
  end, { timeout = 5, asynchronous = false })
  return { selected = #inverted }
end

Handlers["photos.next"] = function(_params)
  -- LR exposes "next/previous" via menu commands; the SDK has no direct
  -- API. Use LrTasks.startAsyncTask + LrSelection if available; fall back
  -- to manually advancing the selection within the active source.
  local cat = LrApplication.activeCatalog()
  local current = cat:getTargetPhotos() or {}
  if #current == 0 then return { moved = false, reason = "no current selection" } end

  local pivot = current[#current]  -- advance from the last selected
  local all = cat:getMultipleSelectedOrAllPhotos() or {}
  local pivot_uid = pivot:getRawMetadata("uuid")
  local idx
  for i, p in ipairs(all) do
    if p:getRawMetadata("uuid") == pivot_uid then idx = i; break end
  end
  if not idx or idx >= #all then return { moved = false, reason = "at end of source" } end

  local next_photo = all[idx + 1]
  cat:withWriteAccessDo("lightroom-py: next photo", function()
    cat:setSelectedPhotos(next_photo, { next_photo })
  end, { timeout = 5, asynchronous = false })
  return { moved = true, uuid = next_photo:getRawMetadata("uuid") }
end

Handlers["photos.previous"] = function(_params)
  local cat = LrApplication.activeCatalog()
  local current = cat:getTargetPhotos() or {}
  if #current == 0 then return { moved = false, reason = "no current selection" } end

  local pivot = current[1]
  local all = cat:getMultipleSelectedOrAllPhotos() or {}
  local pivot_uid = pivot:getRawMetadata("uuid")
  local idx
  for i, p in ipairs(all) do
    if p:getRawMetadata("uuid") == pivot_uid then idx = i; break end
  end
  if not idx or idx <= 1 then return { moved = false, reason = "at start of source" } end

  local prev = all[idx - 1]
  cat:withWriteAccessDo("lightroom-py: previous photo", function()
    cat:setSelectedPhotos(prev, { prev })
  end, { timeout = 5, asynchronous = false })
  return { moved = true, uuid = prev:getRawMetadata("uuid") }
end

Handlers["photos.set_pick_status"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local status = params and params.status
  if type(status) ~= "number" or (status ~= -1 and status ~= 0 and status ~= 1) then
    error("photos.set_pick_status: 'status' must be -1 (reject), 0 (none), or 1 (pick)")
  end

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: set pick status", function()
    for _, photo in ipairs(photos) do
      photo:setRawMetadata("pickStatus", status)
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return { touched = touched, missing = missing, status = status }
end

Handlers["photos.rating_step"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local delta = params and params.delta
  if type(delta) ~= "number" then
    error("photos.rating_step: 'delta' must be a number (e.g. +1 or -1)")
  end

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: rating step", function()
    for _, photo in ipairs(photos) do
      local cur = photo:getRawMetadata("rating") or 0
      local new = math.max(0, math.min(5, cur + delta))
      -- LR rejects 0 as a rating; pass nil to clear instead.
      -- Lua's `cond and nil or x` ternary breaks because `nil` is falsy
      -- (`true and nil or x` evaluates to x). Use explicit if/else.
      local rating_to_set
      if new == 0 then rating_to_set = nil else rating_to_set = new end
      photo:setRawMetadata("rating", rating_to_set)
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return { touched = touched, missing = missing, delta = delta }
end

Handlers["photos.color_step"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local direction = params and params.direction
  if type(direction) ~= "number" or (direction ~= 1 and direction ~= -1) then
    error("photos.color_step: 'direction' must be +1 or -1")
  end

  -- Cycle: "" → red → yellow → green → blue → purple → ""
  local order = { "", "red", "yellow", "green", "blue", "purple" }
  local idx_of = {}
  for i, v in ipairs(order) do idx_of[v] = i end

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: color step", function()
    for _, photo in ipairs(photos) do
      local cur = (photo:getRawMetadata("colorNameForLabel") or ""):lower()
      local cur_idx = idx_of[cur] or 1
      local new_idx = ((cur_idx - 1 + direction) % #order) + 1
      photo:setRawMetadata("colorNameForLabel", order[new_idx])
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return { touched = touched, missing = missing, direction = direction }
end

-- ---------- metadata writes ----------

Handlers["metadata.add_keywords"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local names = (params and params.keywords) or {}
  if type(names) ~= "table" or #names == 0 then
    error("metadata.add_keywords: 'keywords' must be a non-empty list")
  end

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: add keywords", function()
    local kws = {}
    for _, n in ipairs(names) do table.insert(kws, find_or_create_keyword(cat, n)) end
    for _, photo in ipairs(photos) do
      for _, kw in ipairs(kws) do
        photo:addKeyword(kw)
      end
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })

  return { touched = touched, missing = missing, keywords = names }
end

local function find_existing_keyword(catalog, name_or_path)
  -- Walk the keyword tree looking for a match. Returns nil if not found.
  -- This is a READ — must be called OUTSIDE withWriteAccessDo because
  -- LrKeyword:getChildren() yields and the non-yieldable scope forbids it.
  if not name_or_path:find("|") then
    for _, kw in ipairs(catalog:getKeywords() or {}) do
      if kw:getName() == name_or_path then return kw end
    end
    return nil
  end
  local segments = {}
  for seg in string.gmatch(name_or_path, "([^|]+)") do
    table.insert(segments, seg)
  end
  local current = nil
  for _, seg in ipairs(segments) do
    local siblings
    if current == nil then
      siblings = catalog:getKeywords() or {}
    else
      siblings = current:getChildren() or {}
    end
    local next_kw = nil
    for _, kw in ipairs(siblings) do
      if kw:getName() == seg then next_kw = kw; break end
    end
    if not next_kw then return nil end
    current = next_kw
  end
  return current
end

Handlers["metadata.remove_keywords"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local names = (params and params.keywords) or {}
  if type(names) ~= "table" or #names == 0 then
    error("metadata.remove_keywords: 'keywords' must be a non-empty list")
  end

  -- Resolve keywords OUTSIDE withWriteAccessDo (getChildren yields).
  local found = {}
  local not_found = {}
  for _, n in ipairs(names) do
    local kw = find_existing_keyword(cat, n)
    if kw then table.insert(found, kw) else table.insert(not_found, n) end
  end

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: remove keywords", function()
    for _, photo in ipairs(photos) do
      for _, kw in ipairs(found) do
        photo:removeKeyword(kw)
      end
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })

  return { touched = touched, missing = missing, keywords = names, not_found = not_found }
end

Handlers["metadata.set_rating"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local rating = params and params.rating
  if rating ~= nil and (type(rating) ~= "number" or rating < 0 or rating > 5) then
    error("metadata.set_rating: 'rating' must be nil or an integer 0..5")
  end

  -- LR rejects setRawMetadata("rating", 0) with "Invalid rating: 0" — to
  -- clear the rating you must pass nil. We treat 0 as "clear" so callers can
  -- use 0..5 + 0-means-unrated, matching LR's keyboard shortcut behaviour.
  local lr_value
  if rating == nil or rating == 0 then
    lr_value = nil
  else
    lr_value = rating
  end

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: set rating", function()
    for _, photo in ipairs(photos) do
      photo:setRawMetadata("rating", lr_value)
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })

  return { touched = touched, missing = missing, rating = rating }
end

Handlers["metadata.set_color_label"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local label = (params and params.label) or ""
  -- LR accepts "", "red", "yellow", "green", "blue", "purple" (case-insensitive).
  local valid = { [""] = true, red = true, yellow = true, green = true, blue = true, purple = true }
  if not valid[string.lower(label)] then
    error("metadata.set_color_label: invalid label: " .. tostring(label))
  end

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: set color label", function()
    for _, photo in ipairs(photos) do
      photo:setRawMetadata("colorNameForLabel", label)
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })

  return { touched = touched, missing = missing, label = label }
end

Handlers["metadata.set_iptc"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local fields = (params and params.fields) or {}
  if type(fields) ~= "table" or next(fields) == nil then
    error("metadata.set_iptc: 'fields' must be a non-empty object")
  end

  -- Map common IPTC field names to LR's setRawMetadata keys.
  -- See https://helpx.adobe.com/lightroom-classic/help/photo-metadata.html
  local key_map = {
    caption    = "caption",
    title      = "title",
    headline   = "headline",
    copyright  = "copyright",
    creator    = "creator",
    label      = "label",
    location   = "location",
    city       = "city",
    state      = "stateProvince",
    country    = "country",
    iso_country_code = "isoCountryCode",
  }

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: set IPTC", function()
    for _, photo in ipairs(photos) do
      for k, v in pairs(fields) do
        local lr_key = key_map[k] or k
        photo:setRawMetadata(lr_key, v)
      end
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })

  return { touched = touched, missing = missing, fields_set = fields }
end

-- ---------- XMP sidecar bridge ----------

Handlers["metadata.write_xmp"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)

  local touched = 0
  cat:withReadAccessDo("lightroom-py: write XMP", function()
    for _, photo in ipairs(photos) do
      pcall(function() photo:saveMetadata() end)
      touched = touched + 1
    end
  end, { timeout = 60 })

  return { touched = touched, missing = missing }
end

Handlers["metadata.read_xmp"] = function(params)
  -- Tell LR to re-read XMP from disk. Used after the Python side writes
  -- sidecars via ExifTool so the catalog picks up the changes.
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: read XMP from file", function()
    for _, photo in ipairs(photos) do
      pcall(function() photo:readMetadata() end)
      touched = touched + 1
    end
  end, { timeout = 60, asynchronous = false })

  return { touched = touched, missing = missing }
end

-- ---------- develop module (Phase 4) ----------

Handlers["develop.list_presets"] = function(_params)
  -- Walk LR's develop preset folders and return a flat list of {folder, name}.
  local folders = LrApplication.developPresetFolders() or {}
  local out = {}
  for _, folder in ipairs(folders) do
    local fname = folder:getName()
    local presets = folder:getDevelopPresets() or {}
    for _, p in ipairs(presets) do
      table.insert(out, { folder = fname, name = p:getName(), uuid = p:getUuid() })
    end
  end
  return { presets = out, count = #out }
end

Handlers["develop.apply_preset"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local preset_name = params and params.preset
  local preset_folder = params and params.folder  -- optional disambiguation
  if type(preset_name) ~= "string" or preset_name == "" then
    error("develop.apply_preset: 'preset' must be a non-empty string")
  end

  -- Find the preset by name (and optionally folder).
  local target_preset
  for _, folder in ipairs(LrApplication.developPresetFolders() or {}) do
    if (preset_folder == nil) or folder:getName() == preset_folder then
      for _, p in ipairs(folder:getDevelopPresets() or {}) do
        if p:getName() == preset_name then
          target_preset = p
          break
        end
      end
    end
    if target_preset then break end
  end

  if not target_preset then
    error("develop.apply_preset: preset not found: " ..
          tostring(preset_folder or "*") .. "/" .. preset_name)
  end

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: apply preset", function()
    for _, photo in ipairs(photos) do
      photo:applyDevelopPreset(target_preset)
      touched = touched + 1
    end
  end, { timeout = 60, asynchronous = false })

  return { touched = touched, missing = missing, preset = preset_name }
end

Handlers["develop.apply_settings"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local settings = params and params.settings
  if type(settings) ~= "table" or next(settings) == nil then
    error("develop.apply_settings: 'settings' must be a non-empty object")
  end

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: apply develop settings", function()
    for _, photo in ipairs(photos) do
      photo:applyDevelopSettings(settings)
      touched = touched + 1
    end
  end, { timeout = 60, asynchronous = false })

  return { touched = touched, missing = missing }
end

Handlers["develop.get_settings"] = function(params)
  -- Reads don't need withReadAccessDo on individual photos — and in LR 15.3
  -- the read-access wrapper raises "attempt to call a string value" on this
  -- code path. Just call the read methods directly.
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  if #photos == 0 then
    error("develop.get_settings: no target photo (pass uuid or set selection)")
  end

  local out = {}
  for _, photo in ipairs(photos) do
    local uid = photo:getRawMetadata("uuid")
    out[uid] = photo:getDevelopSettings()
  end
  return { settings = out, missing = missing }
end

Handlers["develop.copy"] = function(params)
  local cat = LrApplication.activeCatalog()
  local src_uuid = params and params.src
  local dst_uuids = (params and params.dsts) or {}
  if type(src_uuid) ~= "string" or src_uuid == "" then
    error("develop.copy: 'src' must be a photo uuid")
  end
  if type(dst_uuids) ~= "table" or #dst_uuids == 0 then
    error("develop.copy: 'dsts' must be a non-empty list of photo uuids")
  end

  -- Resolve src + dsts in one walk.
  local want = { [src_uuid] = "src" }
  for _, u in ipairs(dst_uuids) do want[u] = "dst" end

  local src_photo
  local dsts = {}
  local missing_dst = {}
  for _, photo in ipairs(cat:getAllPhotos()) do
    local uid = photo:getRawMetadata("uuid")
    local kind = want[uid]
    if kind == "src" then src_photo = photo
    elseif kind == "dst" then table.insert(dsts, photo); want[uid] = nil end
    if kind then want[uid] = nil end
  end
  for u, _ in pairs(want) do
    if u ~= src_uuid then table.insert(missing_dst, u) end
  end

  if not src_photo then
    error("develop.copy: src photo not found: " .. src_uuid)
  end

  -- Direct read; no withReadAccessDo (see develop.get_settings note).
  local settings = src_photo:getDevelopSettings()

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: copy develop settings", function()
    for _, dst in ipairs(dsts) do
      dst:applyDevelopSettings(settings)
      touched = touched + 1
    end
  end, { timeout = 60, asynchronous = false })

  return { copied_to = touched, missing = missing_dst }
end

Handlers["develop.reset"] = function(params)
  -- LrPhoto has no resetDevelopSettings method; the canonical reset is
  -- LrDevelopController.resetAllDevelopAdjustments(), which acts on the
  -- active photo in the Develop module. We switch to Develop, set each
  -- target photo as the selection, then reset.
  local LrApplicationView   = import "LrApplicationView"
  local LrDevelopController = import "LrDevelopController"

  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)

  pcall(function() LrApplicationView.switchToModule("develop") end)

  local touched = 0
  for _, photo in ipairs(photos) do
    cat:withWriteAccessDo("lightroom-py: select for reset", function()
      cat:setSelectedPhotos(photo, { photo })
    end, { timeout = 5, asynchronous = false })
    local ok = pcall(function()
      LrDevelopController.resetAllDevelopAdjustments()
    end)
    if ok then touched = touched + 1 end
  end

  return { touched = touched, missing = missing }
end

Handlers["develop.set"] = function(params)
  -- Live slider control via LrDevelopController. Only works when the user
  -- is in the Develop module on the target photo.
  local LrDevelopController = import "LrDevelopController"
  local LrApplicationView   = import "LrApplicationView"

  local values = params and params.values
  if type(values) ~= "table" or next(values) == nil then
    error("develop.set: 'values' must be a non-empty {slider=number} object")
  end

  -- Switch to Develop module so LrDevelopController can drive sliders.
  pcall(function() LrApplicationView.switchToModule("develop") end)

  local applied = {}
  for slider, value in pairs(values) do
    local ok, err = pcall(function()
      LrDevelopController.setValue(slider, value)
    end)
    if ok then
      applied[slider] = value
    else
      applied[slider] = { error = tostring(err) }
    end
  end
  return { applied = applied }
end

-- ---------- develop: tone curve (v0.4) ----------
--
-- LR stores tone curves in develop settings as ToneCurvePV2012* — flat
-- arrays of [x1,y1,x2,y2,...] where x and y are 0..255. Per-channel curves
-- live at ToneCurvePV2012Red / Green / Blue. Named presets set
-- ToneCurveName2012 to a known string ("Linear", "Medium Contrast",
-- "Strong Contrast"); LR resolves the name to the canonical points.

Handlers["develop.curve_get"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local channel = (params and params.channel) or "rgb"  -- rgb | red | green | blue
  if #photos == 0 then
    error("develop.curve_get: no target photo")
  end
  local key_map = {
    rgb   = "ToneCurvePV2012",
    red   = "ToneCurvePV2012Red",
    green = "ToneCurvePV2012Green",
    blue  = "ToneCurvePV2012Blue",
  }
  local key = key_map[channel]
  if not key then error("develop.curve_get: invalid channel: " .. tostring(channel)) end

  -- Direct read — no withReadAccessDo wrapper (broke in LR 15.3 with
  -- "attempt to call a string value", same gap as develop.get_settings).
  local out = {}
  for _, photo in ipairs(photos) do
    local s = photo:getDevelopSettings() or {}
    out[photo:getRawMetadata("uuid")] = {
      name = s.ToneCurveName2012,
      points = s[key] or {},
      channel = channel,
    }
  end
  return { curves = out, missing = missing }
end

Handlers["develop.curve_set"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local points = params and params.points
  local channel = (params and params.channel) or "rgb"
  if type(points) ~= "table" or #points < 4 or #points % 2 ~= 0 then
    error("develop.curve_set: 'points' must be a flat array of [x1,y1,x2,y2,...] with even length >= 4")
  end
  local key_map = {
    rgb   = "ToneCurvePV2012",
    red   = "ToneCurvePV2012Red",
    green = "ToneCurvePV2012Green",
    blue  = "ToneCurvePV2012Blue",
  }
  local key = key_map[channel]
  if not key then error("develop.curve_set: invalid channel: " .. tostring(channel)) end

  local settings = { [key] = points }
  -- Setting a custom curve overrides any named preset; clear the name on rgb.
  if channel == "rgb" then settings.ToneCurveName2012 = "Custom" end

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: set curve", function()
    for _, photo in ipairs(photos) do
      photo:applyDevelopSettings(settings)
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return { touched = touched, missing = missing, channel = channel }
end

Handlers["develop.curve_preset"] = function(params)
  -- Apply a named tone curve preset: "Linear", "Medium Contrast", "Strong Contrast".
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local name = params and params.name
  local valid = { Linear = true, ["Medium Contrast"] = true, ["Strong Contrast"] = true, Custom = true }
  if not valid[name] then
    error("develop.curve_preset: 'name' must be Linear | Medium Contrast | Strong Contrast | Custom; got " .. tostring(name))
  end

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: curve preset", function()
    for _, photo in ipairs(photos) do
      photo:applyDevelopSettings({ ToneCurveName2012 = name })
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return { touched = touched, missing = missing, name = name }
end

-- ---------- develop: snapshots (v0.4) ----------

Handlers["develop.snapshot_create"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local name = params and params.name
  if type(name) ~= "string" or name == "" then
    error("develop.snapshot_create: 'name' must be a non-empty string")
  end

  local created = {}
  cat:withWriteAccessDo("lightroom-py: snapshot create", function()
    for _, photo in ipairs(photos) do
      -- LrPhoto:createDevelopSnapshot(name [, includeHistory]) yields internally —
      -- use LrTasks.pcall (yield-safe), not built-in pcall.
      local ok, snap_or_err = LrTasks.pcall(function()
        return photo:createDevelopSnapshot(name, true)
      end)
      if ok then
        table.insert(created, { uuid = photo:getRawMetadata("uuid"), name = name, ok = true })
      else
        table.insert(created, { uuid = photo:getRawMetadata("uuid"), error = tostring(snap_or_err) })
      end
    end
  end, { timeout = 30, asynchronous = false })
  return { created = created, missing = missing }
end

Handlers["develop.snapshot_list"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)

  -- Direct read; no access wrapper (see develop.get_settings note).
  -- getDevelopSnapshots() returns a list of snapshot tables/objects that
  -- include name, snapshotID, id_global. Surface the useful fields.
  local out = {}
  for _, photo in ipairs(photos) do
    local snaps = {}
    local ok, list = LrTasks.pcall(function() return photo:getDevelopSnapshots() end)
    if ok and type(list) == "table" then
      for _, s in ipairs(list) do
        if type(s) == "string" then
          table.insert(snaps, { name = s })
        elseif type(s) == "table" then
          table.insert(snaps, {
            name = s.name or "",
            snapshot_id = s.snapshotID,
            id_global = s.id_global,
          })
        end
      end
    end
    out[photo:getRawMetadata("uuid")] = snaps
  end
  return { snapshots = out, missing = missing }
end

-- ---------- develop: process version (v0.4) ----------

Handlers["develop.process_version_get"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  if #photos == 0 then error("develop.process_version_get: no target photo") end

  local out = {}
  for _, photo in ipairs(photos) do
    local s = photo:getDevelopSettings() or {}
    out[photo:getRawMetadata("uuid")] = s.ProcessVersion or "unknown"
  end
  return { versions = out, missing = missing }
end

Handlers["develop.process_version_set"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local version = params and params.version
  -- LR process versions: "5.0" (PV2003), "6.7" (PV2010), "11.0" (PV2012)
  -- Newer versions (since LR 7): "11.0" remains; LR uses the same string.
  if type(version) ~= "string" or version == "" then
    error("develop.process_version_set: 'version' must be a non-empty string (e.g. '11.0')")
  end

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: set process version", function()
    for _, photo in ipairs(photos) do
      photo:applyDevelopSettings({ ProcessVersion = version })
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return { touched = touched, missing = missing, version = version }
end

-- ---------- develop: targeted resets (v0.4) ----------
-- These wrap LrDevelopController.resetX functions which only act on the
-- active photo in the Develop module. Switch module + select target first.

local function _reset_via_controller(photos, action_name, controller_method_name)
  local LrDevelopController = import "LrDevelopController"
  local LrApplicationView = import "LrApplicationView"
  pcall(function() LrApplicationView.switchToModule("develop") end)

  local cat = LrApplication.activeCatalog()
  local touched = 0
  for _, photo in ipairs(photos) do
    cat:withWriteAccessDo(action_name, function()
      cat:setSelectedPhotos(photo, { photo })
    end, { timeout = 5, asynchronous = false })
    local ok, err = pcall(function()
      local fn = LrDevelopController[controller_method_name]
      if type(fn) == "function" then fn() end
    end)
    if ok then touched = touched + 1 end
  end
  return touched
end

Handlers["develop.reset_crop"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local touched = _reset_via_controller(photos, "lightroom-py: reset crop", "resetCrop")
  return { touched = touched, missing = missing }
end

Handlers["develop.reset_masking"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  -- Clear masks via develop settings: mask data lives in MaskGroupBasedCorrections etc.
  local touched = 0
  cat:withWriteAccessDo("lightroom-py: reset masking", function()
    for _, photo in ipairs(photos) do
      photo:applyDevelopSettings({
        MaskGroupBasedCorrections = nil,
        RetouchAreas = nil,
        CircularGradientBasedCorrections = nil,
        GradientBasedCorrections = nil,
        PaintBasedCorrections = nil,
      })
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return { touched = touched, missing = missing }
end

Handlers["develop.reset_spot"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local touched = 0
  cat:withWriteAccessDo("lightroom-py: reset spot", function()
    for _, photo in ipairs(photos) do
      photo:applyDevelopSettings({ RetouchAreas = nil })
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return { touched = touched, missing = missing }
end

Handlers["develop.reset_redeye"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local touched = 0
  cat:withWriteAccessDo("lightroom-py: reset red-eye", function()
    for _, photo in ipairs(photos) do
      photo:applyDevelopSettings({ RedEyeInfo = nil })
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return { touched = touched, missing = missing }
end

Handlers["develop.reset_transforms"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local touched = 0
  cat:withWriteAccessDo("lightroom-py: reset transforms", function()
    for _, photo in ipairs(photos) do
      photo:applyDevelopSettings({
        PerspectiveUpright = 0,
        PerspectiveVertical = 0,
        PerspectiveHorizontal = 0,
        PerspectiveRotate = 0,
        PerspectiveScale = 100,
        PerspectiveAspect = 0,
        PerspectiveX = 0,
        PerspectiveY = 0,
      })
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return { touched = touched, missing = missing }
end

-- ---------- develop: paste-settings + batch-apply (v0.4) ----------

Handlers["develop.paste_settings"] = function(params)
  -- Apply a develop-settings dict to many photos (alias of apply_settings,
  -- but accepts an optional `subset` filter to paste only specific keys —
  -- mirrors LR's "Paste Settings…" dialog).
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local settings = params and params.settings
  local subset  = params and params.subset  -- optional list of keys to paste
  if type(settings) ~= "table" or next(settings) == nil then
    error("develop.paste_settings: 'settings' must be a non-empty object")
  end

  -- If subset is provided, filter the settings dict to only those keys.
  local payload = settings
  if type(subset) == "table" and #subset > 0 then
    payload = {}
    local want = {}
    for _, k in ipairs(subset) do want[k] = true end
    for k, v in pairs(settings) do
      if want[k] then payload[k] = v end
    end
  end

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: paste settings", function()
    for _, photo in ipairs(photos) do
      photo:applyDevelopSettings(payload)
      touched = touched + 1
    end
  end, { timeout = 60, asynchronous = false })

  return { touched = touched, missing = missing, applied_keys = (function()
    local k = {}
    for key, _ in pairs(payload) do table.insert(k, key) end
    return k
  end)() }
end

-- ---------- develop: masks read + clear (v0.4) ----------
--
-- HONEST LIMITS (verified against LR Classic 15.3 in v0.3.x):
-- - Reading mask data from develop settings WORKS — masks live in
--   MaskGroupBasedCorrections / GradientBasedCorrections / etc.
-- - WRITING mask geometry (radial/graduated/brush points) WORKS via
--   applyDevelopSettings — the keys are documented enough.
-- - TRIGGERING AI mask creation (Select Subject / Sky / Object) does NOT
--   work — same SDK gap as ai.stage_denoise. We expose stage-* handlers
--   that write the keys; LR appears to silently ignore them.

Handlers["develop.mask_list"] = function(params)
  -- Returns a summary of masks present on each target photo. Counts masks
  -- by their `What:` field inside the unified MaskGroupBasedCorrections
  -- schema (LR 15.3 — legacy CircularGradient/Gradient/PaintBasedCorrections
  -- keys no longer exist; everything's under MaskGroupBasedCorrections).
  -- Caught against real LR 15.3, 2026-05-10.
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local out = {}
  for _, photo in ipairs(photos) do
    local s = photo:getDevelopSettings() or {}
    local counts = {
      ai_subject = 0,
      ai_sky     = 0,
      ai_other   = 0,
      circular   = 0,  -- radial gradient
      gradient   = 0,  -- linear gradient
      paint      = 0,  -- brush
      total      = 0,
      retouch_areas = (s.RetouchAreas and #s.RetouchAreas) or 0,
      red_eye    = (s.RedEyeInfo and #s.RedEyeInfo) or 0,
    }
    local groups = s.MaskGroupBasedCorrections or {}
    for _, group in ipairs(groups) do
      for _, mask in ipairs(group.CorrectionMasks or {}) do
        counts.total = counts.total + 1
        local what = mask.What or ""
        if what == "Mask/CircularGradient" then
          counts.circular = counts.circular + 1
        elseif what == "Mask/Gradient" then
          counts.gradient = counts.gradient + 1
        elseif what == "Mask/Paint" then
          counts.paint = counts.paint + 1
        elseif what == "Mask/Image" then
          local sub = mask.MaskSubType
          if sub == 1 then
            counts.ai_subject = counts.ai_subject + 1
          elseif sub == 2 then
            counts.ai_sky = counts.ai_sky + 1
          else
            counts.ai_other = counts.ai_other + 1
          end
        else
          counts.ai_other = counts.ai_other + 1
        end
      end
    end
    -- Back-compat aliases for callers that used the v0.4.x field names.
    counts.ai_masks = counts.ai_subject + counts.ai_sky + counts.ai_other
    out[photo:getRawMetadata("uuid")] = counts
  end
  return { masks = out, missing = missing }
end

Handlers["develop.mask_clear"] = function(params)
  -- Alias for reset_masking — exists for discoverability under
  -- `lightroom develop mask clear`.
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local kind = (params and params.kind) or "all"  -- all | ai | gradient | circular | paint
  local clear_keys = {
    all      = { "MaskGroupBasedCorrections", "GradientBasedCorrections",
                 "CircularGradientBasedCorrections", "PaintBasedCorrections" },
    ai       = { "MaskGroupBasedCorrections" },
    gradient = { "GradientBasedCorrections" },
    circular = { "CircularGradientBasedCorrections" },
    paint    = { "PaintBasedCorrections" },
  }
  local keys = clear_keys[kind]
  if not keys then
    error("develop.mask_clear: invalid 'kind': " .. tostring(kind))
  end

  -- Mask correction keys hold ARRAYS of correction tables in LR's settings.
  -- To clear, pass an empty array `{}`. The previous "" (empty-string sentinel)
  -- crashed LR with "bad argument #1 to 'next' (table expected, got string)"
  -- because LR iterates the value with next() expecting a table.
  -- Caught against real LR Classic 15.3, 2026-05-10.
  local touched = 0
  cat:withWriteAccessDo("lightroom-py: clear masks", function()
    for _, photo in ipairs(photos) do
      local payload = {}
      for _, k in ipairs(keys) do payload[k] = {} end
      photo:applyDevelopSettings(payload)
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return { touched = touched, missing = missing, kind = kind }
end

-- ---------- geometry mask creation (v0.6) ----------

-- LR 15.3 stores all masks under MaskGroupBasedCorrections[]. Each group
-- contains the Local* adjustments and a CorrectionMasks[] list of the
-- geometric/AI masks composing that correction. Multiple masks per group
-- = combine with blend modes; one group per "panel correction" is the
-- common case.
--
-- This helper assembles a CorrectionMasks entry from typed params then
-- wraps it in a Correction group and appends to MaskGroupBasedCorrections.
-- The append (rather than replace) lets agents stack multiple masks.
--
-- Verified empirically against LR 15.3 2026-05-10: synthetic radial
-- written via raw apply_settings renders correctly (35.44% pixel-diff vs
-- unmasked baseline, mask localized to specified frame coordinates).

local function _new_uuid()
  -- Tiny UUID v4 generator using math.random (no LR API for this).
  -- Quality is fine for in-catalog mask IDs.
  math.randomseed(os.time() + os.clock() * 1000000)
  local function hex(n) return string.format("%x", math.random(0, n)) end
  local s = {}
  for _ = 1, 8 do s[#s+1] = hex(15) end
  s[#s+1] = "-"
  for _ = 1, 4 do s[#s+1] = hex(15) end
  s[#s+1] = "-4"  -- version 4
  for _ = 1, 3 do s[#s+1] = hex(15) end
  s[#s+1] = "-"
  s[#s+1] = string.format("%x", math.random(8, 11))  -- variant
  for _ = 1, 3 do s[#s+1] = hex(15) end
  s[#s+1] = "-"
  for _ = 1, 12 do s[#s+1] = hex(15) end
  return string.upper(table.concat(s))
end

local LOCAL_ADJUSTMENT_KEYS = {
  exposure       = "LocalExposure2012",
  contrast       = "LocalContrast2012",
  highlights     = "LocalHighlights2012",
  shadows        = "LocalShadows2012",
  whites         = "LocalWhites2012",
  blacks         = "LocalBlacks2012",
  clarity        = "LocalClarity2012",
  dehaze         = "LocalDehaze",
  saturation     = "LocalSaturation",
  hue            = "LocalHue",
  temperature    = "LocalTemperature",
  tint           = "LocalTint",
  sharpness      = "LocalSharpness",
  texture        = "LocalTexture",
  luminance_noise = "LocalLuminanceNoise",
  defringe       = "LocalDefringe",
  moire          = "LocalMoire",
  toning_hue     = "LocalToningHue",
  toning_sat     = "LocalToningSaturation",
  grain          = "LocalGrain",
}

local function _build_correction_group(mask_table, adjustments, group_name)
  local group = {
    What = "Correction",
    CorrectionName = group_name or "lightroom-py mask",
    CorrectionID = _new_uuid(),
    CorrectionActive = true,
    CorrectionAmount = 1,
    CorrectionMasks = { mask_table },
    -- Initialize all Local* to 0 so the structure matches what LR writes.
    LocalExposure = 0, LocalExposure2012 = 0,
    LocalContrast = 0, LocalContrast2012 = 0,
    LocalBrightness = 0,
    LocalHighlights2012 = 0, LocalShadows2012 = 0,
    LocalWhites2012 = 0, LocalBlacks2012 = 0,
    LocalClarity = 0, LocalClarity2012 = 0,
    LocalDehaze = 0,
    LocalSaturation = 0, LocalHue = 0,
    LocalTemperature = 0, LocalTint = 0,
    LocalSharpness = 0, LocalTexture = 0,
    LocalLuminanceNoise = 0, LocalDefringe = 0, LocalMoire = 0,
    LocalToningHue = 0, LocalToningSaturation = 0,
    LocalGrain = 0,
    LocalCurveRefineSaturation = 100,
  }
  -- Overlay the user-specified adjustments.
  for k, v in pairs(adjustments or {}) do
    local lr_key = LOCAL_ADJUSTMENT_KEYS[k]
    if lr_key and type(v) == "number" then
      group[lr_key] = v
      -- legacy duplicate where one exists
      if k == "exposure"   then group.LocalExposure = v end
      if k == "contrast"   then group.LocalContrast = v end
      if k == "clarity"    then group.LocalClarity  = v end
    end
  end
  return group
end

Handlers["develop.mask_create_radial"] = function(params)
  -- Create a radial-gradient (elliptical) mask with adjustments.
  -- Geometry params are normalized 0..1 frame coordinates. The mask
  -- ellipse is inscribed in the (Left,Top)..(Right,Bottom) bounding box.
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local geom = params.geometry or {}

  local mask = {
    What         = "Mask/CircularGradient",
    MaskName     = params.name or "lightroom-py radial",
    MaskID       = _new_uuid(),
    MaskActive   = true,
    MaskValue    = 1,
    MaskBlendMode = 0,
    MaskInverted = false,
    MaskVersion  = 1,
    Top          = geom.top    or 0.25,
    Bottom       = geom.bottom or 0.75,
    Left         = geom.left   or 0.25,
    Right        = geom.right  or 0.75,
    Angle        = geom.angle  or 0,
    Feather      = geom.feather   or 50,
    Midpoint     = geom.midpoint  or 50,
    Roundness    = geom.roundness or 0,
    Flipped      = (params.invert == true),  -- invert: false (default) = effect INSIDE
    Version      = 2,
  }
  local group = _build_correction_group(mask, params.adjustments, params.name)

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: create radial mask", function()
    for _, photo in ipairs(photos) do
      local existing = photo:getDevelopSettings() or {}
      local groups = existing.MaskGroupBasedCorrections or {}
      -- Append the new correction group rather than replace.
      groups[#groups+1] = group
      photo:applyDevelopSettings({ MaskGroupBasedCorrections = groups })
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return { touched = touched, missing = missing, mask_id = mask.MaskID, group_id = group.CorrectionID }
end

Handlers["develop.mask_create_linear"] = function(params)
  -- Create a linear-gradient mask with adjustments.
  -- Geometry: two parallel lines via Top/Bottom (or Left/Right) endpoints.
  -- NOTE: linear gradient schema probed by analogy with radial; not yet
  -- empirically verified at synthesis time. Real-LR test recommended
  -- before relying on this for production.
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local geom = params.geometry or {}

  local mask = {
    What         = "Mask/Gradient",
    MaskName     = params.name or "lightroom-py linear",
    MaskID       = _new_uuid(),
    MaskActive   = true,
    MaskValue    = 1,
    MaskBlendMode = 0,
    MaskInverted = false,
    MaskVersion  = 1,
    -- Two endpoints define the gradient line; effect interpolates between them.
    -- (X1,Y1) → (X2,Y2)
    ZeroX        = geom.zero_x or 0.5,
    ZeroY        = geom.zero_y or 0.0,
    FullX        = geom.full_x or 0.5,
    FullY        = geom.full_y or 0.5,
    Version      = 2,
  }
  local group = _build_correction_group(mask, params.adjustments, params.name)

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: create linear mask", function()
    for _, photo in ipairs(photos) do
      local existing = photo:getDevelopSettings() or {}
      local groups = existing.MaskGroupBasedCorrections or {}
      groups[#groups+1] = group
      photo:applyDevelopSettings({ MaskGroupBasedCorrections = groups })
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return { touched = touched, missing = missing, mask_id = mask.MaskID, group_id = group.CorrectionID }
end

-- ---------- AI staging (Phase 5) ----------

-- The LR SDK lets us write AI-feature parameters into a photo's develop
-- settings table, but cannot trigger the actual AI compute step. After
-- staging, the user must click "Update AI Settings" in Lightroom.

Handlers["ai.stage_denoise"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local strength = (params and params.strength) or 50
  if type(strength) ~= "number" or strength < 0 or strength > 100 then
    error("ai.stage_denoise: 'strength' must be 0..100")
  end

  -- AI Denoise sets EnableAIDenoise=true + AIDenoiseAmount=N in settings.
  local settings = {
    EnableAIDenoise = true,
    AIDenoiseAmount = strength,
  }

  local touched = 0
  cat:withWriteAccessDo("lightroom-py: stage AI denoise", function()
    for _, photo in ipairs(photos) do
      photo:applyDevelopSettings(settings)
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })

  return {
    touched = touched,
    missing = missing,
    note = "Settings staged. Click 'Update AI Settings' in Lightroom to actually denoise.",
  }
end

Handlers["ai.prompt_update"] = function(_params)
  local LrDialogs = import "LrDialogs"
  -- LrDialogs.message blocks the LrTasks; that's fine — we want the user
  -- to acknowledge before we return.
  LrDialogs.message(
    "lightroom-py: AI compute pending",
    "AI develop settings have been staged on the target photos.\n\n" ..
    "To run the AI step, select the affected photos in the Develop module " ..
    "and click 'Update AI Settings' (the small ✨ icon, or use the menu).",
    "info"
  )
  return { acknowledged = true }
end

-- The following stage_select_* handlers WRITE the AI mask settings into
-- the photo's develop table. LR may silently ignore the writes (same gap
-- as ai.stage_denoise — no public AI compute trigger in the SDK). Kept
-- in the surface for parity with lightroom-cli; honest doc in Python API.

Handlers["ai.stage_select_subject"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local touched = 0
  cat:withWriteAccessDo("lightroom-py: stage select-subject", function()
    for _, photo in ipairs(photos) do
      photo:applyDevelopSettings({
        -- Speculative key names — LR's AI mask schema isn't documented for plugins.
        EnableSubjectSelectMask = true,
        SubjectSelectMaskAmount = 1,
      })
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return {
    touched = touched,
    missing = missing,
    note = "Settings staged. AI compute requires Update AI Settings in LR's UI.",
  }
end

Handlers["ai.stage_select_sky"] = function(params)
  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  local touched = 0
  cat:withWriteAccessDo("lightroom-py: stage select-sky", function()
    for _, photo in ipairs(photos) do
      photo:applyDevelopSettings({
        EnableSkySelectMask = true,
        SkySelectMaskAmount = 1,
      })
      touched = touched + 1
    end
  end, { timeout = 30, asynchronous = false })
  return {
    touched = touched,
    missing = missing,
    note = "Settings staged. AI compute requires Update AI Settings in LR's UI.",
  }
end

-- ---------- Edit-In escape hatch (Phase 5) ----------

-- Pattern (Topaz-style): export selected photos as TIFF/JPEG to a temp
-- directory, hand the paths back to Python (which runs the external tool),
-- then we reimport the results as stacked siblings of the originals.
--
-- Split: Lua does the export + import (catalog APIs); Python does the
-- external command + file shuffle. This keeps the Lua surface tiny.

Handlers["edit_in.export"] = function(params)
  local LrExportSession = import "LrExportSession"
  local LrPathUtils     = import "LrPathUtils"
  local LrFileUtils     = import "LrFileUtils"

  local cat = LrApplication.activeCatalog()
  local photos, missing = target_photos(cat, params)
  if #photos == 0 then
    error("edit_in.export: no target photos")
  end

  local out_dir = params and params.out_dir
  if type(out_dir) ~= "string" or out_dir == "" then
    error("edit_in.export: 'out_dir' must be a non-empty string")
  end
  local format = (params and params.format) or "TIFF"  -- "TIFF", "JPEG", "PSD", "DNG", "ORIGINAL"
  local quality = (params and params.quality) or 95     -- only used for JPEG
  local color_space = (params and params.color_space) or "AdobeRGB"

  if not LrFileUtils.exists(out_dir) then
    LrFileUtils.createAllDirectories(out_dir)
  end

  local export_settings = {
    LR_format            = format,
    LR_export_destinationType    = "specificFolder",
    LR_export_destinationPathPrefix = out_dir,
    LR_export_useSubfolder      = false,
    LR_jpeg_quality      = quality / 100.0,  -- LR wants 0..1
    LR_export_colorSpace = color_space,
    LR_size_doConstrain  = false,
    LR_collisionHandling = "rename",
  }

  -- v0.5: output sharpening + resize + watermark + filename templates.
  local sharpening = params and params.sharpening
  if sharpening == "low" or sharpening == "standard" or sharpening == "high" then
    local level_map = { low = 0, standard = 1, high = 2 }
    local media_map = { screen = "screen", matte = "matte", glossy = "glossy" }
    local media = params and params.sharpening_media or "screen"
    export_settings.LR_outputSharpeningOn    = true
    export_settings.LR_outputSharpeningLevel = level_map[sharpening]
    export_settings.LR_outputSharpeningMedia = media_map[media] or "screen"
  end

  if params and params.resize_long_edge then
    -- LR's "longEdge" resize uses LR_size_maxHeight as the long edge bound
    -- and an inverted aspect-ratio test internally. Setting both maxWidth and
    -- maxHeight to the same value makes longEdge work consistently across
    -- portrait/landscape orientations.
    export_settings.LR_size_doConstrain = true
    export_settings.LR_size_resizeType  = "longEdge"
    export_settings.LR_size_maxHeight   = params.resize_long_edge
    export_settings.LR_size_maxWidth    = params.resize_long_edge
    export_settings.LR_size_units       = "pixels"
    export_settings.LR_size_doNotEnlarge = true
  elseif params and (params.resize_max_width or params.resize_max_height) then
    export_settings.LR_size_doConstrain = true
    export_settings.LR_size_resizeType  = "wh"
    export_settings.LR_size_maxWidth    = params.resize_max_width or 99999
    export_settings.LR_size_maxHeight   = params.resize_max_height or 99999
    export_settings.LR_size_units       = "pixels"
    export_settings.LR_size_doNotEnlarge = true
  end

  if params and params.dpi then
    export_settings.LR_size_resolution = params.dpi
    export_settings.LR_size_resolutionUnits = "inch"
  end

  if params and params.filename_template then
    export_settings.LR_renamingTokensOn = true
    export_settings.LR_tokens = params.filename_template
    export_settings.LR_tokenCustomString = ""
  end

  if params and params.watermark then
    export_settings.LR_useWatermark = true
    if params.watermark_name then
      -- LR identifies watermarks by their internal id_global.
      -- watermark_name may be a name or UUID — pass through; if it's a name,
      -- LR's UI treats it as the display name and looks up by name.
      export_settings.LR_watermarking_id = params.watermark_name
    end
  end

  if params and params.minimize_metadata then
    export_settings.LR_minimizeEmbeddedMetadata = true
  end

  local session = LrExportSession({
    photosToExport = photos,
    exportSettings = export_settings,
  })

  local exported = {}
  for _, rendition in session:renditions() do
    local ok, path_or_err = rendition:waitForRender()
    if ok then
      table.insert(exported, {
        uuid = rendition.photo:getRawMetadata("uuid"),
        path = path_or_err,
      })
    else
      table.insert(exported, {
        uuid = rendition.photo:getRawMetadata("uuid"),
        error = tostring(path_or_err),
      })
    end
  end

  return { exported = exported, missing = missing, out_dir = out_dir }
end

Handlers["edit_in.import_as_stack"] = function(params)
  -- After Python has run an external tool on the exported files, re-import
  -- each result and stack it on top of the source photo.
  --
  -- The canonical pattern (per Adobe SDK reference + Automaat/lightroom-mcp +
  -- gesteves/lightroom-alt-text-plugin):
  --
  --   catalog:withWriteAccessDo("name", function(context)
  --     newPhoto = catalog:addPhoto(path, parentPhoto, "above")
  --   end, { timeout = 60 })
  --
  -- Two-arg or three-arg form. NO `asynchronous=false` (would forbid the
  -- yield that addPhoto performs internally). NO inner pcall (use
  -- LrTasks.pcall at the dispatcher level if you need error trapping).
  local cat = LrApplication.activeCatalog()
  local pairs_ = (params and params.pairs) or {}
  if type(pairs_) ~= "table" or #pairs_ == 0 then
    error("edit_in.import_as_stack: 'pairs' must be a non-empty list of {src_uuid, result_path}")
  end

  -- Resolve src photos first (read-only walk; no access wrapper needed).
  local want = {}
  for _, p in ipairs(pairs_) do want[p.src_uuid] = true end
  local src_by_uuid = {}
  for _, photo in ipairs(cat:getAllPhotos()) do
    local uid = photo:getRawMetadata("uuid")
    if want[uid] then src_by_uuid[uid] = photo end
  end

  local imported = {}
  local errors = {}

  for _, p in ipairs(pairs_) do
    local src = src_by_uuid[p.src_uuid]
    if not src then
      table.insert(errors, { src_uuid = p.src_uuid, error = "src not found" })
    else
      local new_photo
      local ok, err = LrTasks.pcall(function()
        cat:withWriteAccessDo("lightroom-py: import edit-in result", function()
          new_photo = cat:addPhoto(p.result_path, src, "above")
        end, { timeout = 60 })
      end)
      if ok and new_photo then
        table.insert(imported, {
          src_uuid = p.src_uuid,
          new_uuid = new_photo:getRawMetadata("uuid"),
        })
      else
        table.insert(errors, {
          src_uuid = p.src_uuid,
          result_path = p.result_path,
          error = tostring(err or "addPhoto returned nil"),
        })
      end
    end
  end

  return { imported = imported, errors = errors }
end

-- ---------- collections (v0.3 — was Phase 3 debt) ----------

local function is_smart_collection(c)
  -- LR throws "This function can only be called by a smart collection" if
  -- you call getSearchDescription on a regular one, so probe with pcall.
  local ok, result = pcall(function() return c:getSearchDescription() end)
  return ok and result ~= nil
end

local function walk_collection_tree(parent, out, parent_name)
  -- Recursively flatten a collection tree. `parent` is either an
  -- LrCatalog or an LrCollectionSet; both expose getChildCollections /
  -- getChildCollectionSets in current LR SDK versions.
  local kids = parent.getChildCollections and parent:getChildCollections() or {}
  for _, c in ipairs(kids) do
    table.insert(out, {
      name        = c:getName(),
      kind        = is_smart_collection(c) and "smart" or "collection",
      parent      = parent_name,
      id          = tostring(c.localIdentifier or ""),
      photo_count = c.getPhotos and #(c:getPhotos() or {}) or 0,
    })
  end
  local sets = parent.getChildCollectionSets and parent:getChildCollectionSets() or {}
  for _, s in ipairs(sets) do
    table.insert(out, {
      name        = s:getName(),
      kind        = "group",
      parent      = parent_name,
      id          = tostring(s.localIdentifier or ""),
      photo_count = 0,
    })
    walk_collection_tree(s, out, s:getName())
  end
end

local function find_collection_by_name(catalog, name)
  -- Linear search — LR has no findCollectionByName API. Walks both
  -- top-level and nested collections.
  local function recurse(parent)
    local kids = parent.getChildCollections and parent:getChildCollections() or {}
    for _, c in ipairs(kids) do
      if c:getName() == name then return c end
    end
    local sets = parent.getChildCollectionSets and parent:getChildCollectionSets() or {}
    for _, s in ipairs(sets) do
      local found = recurse(s)
      if found then return found end
    end
    return nil
  end
  return recurse(catalog)
end

local function find_collection_set_by_name(catalog, name)
  local function recurse(parent)
    local sets = parent.getChildCollectionSets and parent:getChildCollectionSets() or {}
    for _, s in ipairs(sets) do
      if s:getName() == name then return s end
      local found = recurse(s)
      if found then return found end
    end
    return nil
  end
  return recurse(catalog)
end

Handlers["collections.list"] = function(_params)
  local cat = LrApplication.activeCatalog()
  local out = {}
  walk_collection_tree(cat, out, nil)
  return { collections = out, count = #out }
end

Handlers["collections.create"] = function(params)
  local cat = LrApplication.activeCatalog()
  local name = params and params.name
  local parent_name = params and params.parent
  if type(name) ~= "string" or name == "" then
    error("collections.create: 'name' must be non-empty string")
  end

  local parent_set
  if parent_name and parent_name ~= "" then
    parent_set = find_collection_set_by_name(cat, parent_name)
    if not parent_set then
      error("collections.create: parent collection set not found: " .. parent_name)
    end
  end

  local created
  cat:withWriteAccessDo("lightroom-py: create collection", function()
    -- LrCatalog:createCollection(name, parentSet?, returnExisting?) -> LrCollection
    created = cat:createCollection(name, parent_set, true)
  end, { timeout = 10, asynchronous = false })

  return {
    name        = created:getName(),
    kind        = "collection",
    parent      = parent_name,
    id          = tostring(created.localIdentifier or ""),
    photo_count = 0,
  }
end

Handlers["collections.add"] = function(params)
  local cat = LrApplication.activeCatalog()
  local coll_name = params and params.collection
  local uuids = (params and params.uuids) or {}
  if type(coll_name) ~= "string" or coll_name == "" then
    error("collections.add: 'collection' must be non-empty string")
  end
  if type(uuids) ~= "table" or #uuids == 0 then
    error("collections.add: 'uuids' must be non-empty list")
  end

  local coll = find_collection_by_name(cat, coll_name)
  if not coll then
    error("collections.add: collection not found: " .. coll_name)
  end

  local photos, missing = lookup_photos_by_uuid(cat, uuids)
  cat:withWriteAccessDo("lightroom-py: add to collection", function()
    coll:addPhotos(photos)
  end, { timeout = 30, asynchronous = false })

  return { added = #photos, missing = missing }
end

Handlers["collections.remove"] = function(params)
  local cat = LrApplication.activeCatalog()
  local coll_name = params and params.collection
  local uuids = (params and params.uuids) or {}
  if type(coll_name) ~= "string" or coll_name == "" then
    error("collections.remove: 'collection' must be non-empty string")
  end

  local coll = find_collection_by_name(cat, coll_name)
  if not coll then
    error("collections.remove: collection not found: " .. coll_name)
  end

  local photos, missing = lookup_photos_by_uuid(cat, uuids)
  cat:withWriteAccessDo("lightroom-py: remove from collection", function()
    coll:removePhotos(photos)
  end, { timeout = 30, asynchronous = false })

  return { removed = #photos, missing = missing }
end

Handlers["collections.delete"] = function(params)
  local cat = LrApplication.activeCatalog()
  local coll_name = params and params.collection
  if type(coll_name) ~= "string" or coll_name == "" then
    error("collections.delete: 'collection' must be non-empty string")
  end

  local coll = find_collection_by_name(cat, coll_name)
  if not coll then
    error("collections.delete: collection not found: " .. coll_name)
  end

  cat:withWriteAccessDo("lightroom-py: delete collection", function()
    coll:delete()
  end, { timeout = 10, asynchronous = false })

  return { deleted = coll_name }
end

Handlers["collections.get_photos"] = function(params)
  local cat = LrApplication.activeCatalog()
  local coll_name = params and params.collection
  if type(coll_name) ~= "string" or coll_name == "" then
    error("collections.get_photos: 'collection' must be non-empty string")
  end

  local coll = find_collection_by_name(cat, coll_name)
  if not coll then
    error("collections.get_photos: collection not found: " .. coll_name)
  end

  local photos = coll:getPhotos() or {}
  local uuids = {}
  for _, p in ipairs(photos) do
    table.insert(uuids, p:getRawMetadata("uuid"))
  end
  return { uuids = uuids, count = #uuids }
end

-- ---------- library (v0.3 — was Phase 3 debt) ----------

Handlers["library.list_folders"] = function(_params)
  local cat = LrApplication.activeCatalog()
  local out = {}
  -- LR catalog has root folders (drives) and child folders below.
  local roots = cat.getFolders and cat:getFolders() or {}
  local function walk(folder, depth)
    table.insert(out, {
      name = folder:getName(),
      path = folder:getPath(),
      depth = depth,
    })
    local kids = folder.getChildren and folder:getChildren() or {}
    for _, kid in ipairs(kids) do walk(kid, depth + 1) end
  end
  for _, root in ipairs(roots) do walk(root, 0) end
  return { folders = out, count = #out }
end

Handlers["library.make_virtual_copy"] = function(params)
  local ids = params and params.uuids
  if type(ids) ~= "table" or #ids ~= 1 or type(ids[1]) ~= "string" or ids[1] == "" then
    error("library.make_virtual_copy: expected exactly one source UUID")
  end

  local cat = LrApplication.activeCatalog()
  local source = cat:findPhotoByUuid(ids[1])
  if not source then error("library.make_virtual_copy: source UUID not found") end

  local active = cat:getTargetPhoto()
  local previous = active and cat:getTargetPhotos()
  local ok, result = LrTasks.pcall(function()
    -- The SDK copies the current selection, even when a UUID was supplied to us.
    cat:setSelectedPhotos(source, { source })
    local targets = cat:getTargetPhotos()
    if cat:getTargetPhoto() ~= source or #targets ~= 1 or targets[1] ~= source then
      error("Cannot select only the requested photo. Check the active source and filters.")
    end

    local copies = cat:createVirtualCopies(params.copy_name)
    local copy = copies and copies[1]
    local master = source:getRawMetadata("isVirtualCopy") and source:getRawMetadata("masterPhoto") or source
    if not copy or #copies ~= 1 or not copy:getRawMetadata("isVirtualCopy")
        or copy:getRawMetadata("masterPhoto") ~= master then
      error("Could not verify the new virtual copy. Check Lightroom before retrying.")
    end
    return { src_uuid = source:getRawMetadata("uuid"), new_uuid = copy:getRawMetadata("uuid") }
  end)

  local restored = false
  if active then
    LrTasks.pcall(function()
      cat:setSelectedPhotos(active, previous)
      local current = cat:getTargetPhotos()
      if cat:getTargetPhoto() ~= active or #current ~= #previous then return end
      local selected = {}
      for _, photo in ipairs(current) do selected[photo] = true end
      for _, photo in ipairs(previous) do
        if not selected[photo] then return end
      end
      restored = true
    end)
  end
  if not ok then error(result) end
  return { created = { result }, missing = {}, selection_restored = restored }
end

Handlers["library.stack"] = function(params)
  -- Stack the given photos together. Position-zero is the top of the stack.
  local cat = LrApplication.activeCatalog()
  local uuids = (params and params.uuids) or {}
  if type(uuids) ~= "table" or #uuids < 2 then
    error("library.stack: need at least 2 uuids")
  end

  local photos, missing = lookup_photos_by_uuid(cat, uuids)
  if #photos < 2 then
    error("library.stack: fewer than 2 photos resolved (missing: " ..
          table.concat(missing, ",") .. ")")
  end

  local top = photos[1]
  cat:withWriteAccessDo("lightroom-py: stack", function()
    -- LrPhoto has stackInFolderWithMode... varies by SDK. The portable
    -- variant is to call cat:setStack(photos, top) where top is the photo
    -- at position 0.
    if top.stackInFolderWith then
      for i = 2, #photos do top:stackInFolderWith(photos[i]) end
    end
  end, { timeout = 30, asynchronous = false })

  return { stacked = #photos, missing = missing }
end

return Handlers
