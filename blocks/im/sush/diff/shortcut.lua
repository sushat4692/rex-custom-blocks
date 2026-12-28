local FLAVOR = "im.sush.diff.review"
local SPLIT_RATIO = 0.5

local function strip_file_url(p)
  if p:match("^file://") then
    p = p:gsub("^file://", "")
    p = p:gsub("%%(%x%x)", function(h)
      return string.char(tonumber(h, 16))
    end)
  end
  return p
end

local function git_root(dir)
  if not dir or dir == "" then
    return nil
  end
  local r = rex.exec({ "git", "-C", dir, "rev-parse", "--show-toplevel" }, { timeout = 5 })
  if r and r.ok then
    local root = r.stdout:gsub("%s+$", "")
    if root ~= "" then
      return root
    end
  end
  return nil
end

local function find_active_window(view)
  if not view then
    return nil
  end
  for _, w in ipairs(view.windows or {}) do
    if w.window_id == view.active_window_id then
      return w
    end
  end
  return nil
end

local function find_diff_blocks(window)
  local floating = nil
  local tiled = nil
  for _, layer in ipairs(window.layers or {}) do
    for _, b in ipairs(layer.blocks or {}) do
      if b.flavor == FLAVOR then
        if layer.kind == "floating" then
          if not floating then
            floating = { layer = layer, block = b }
          end
        elseif not tiled then
          tiled = b
        end
      end
    end
  end
  return floating, tiled
end

local function resolve_cwd(ctx, args)
  if args and args.cwd and args.cwd ~= "" then
    return git_root(args.cwd) or args.cwd
  end
  local view = rex.session.view{ session_id = ctx.session_id }
  local w = find_active_window(view)
  if not w then
    return nil
  end
  local candidates = {}
  if w.focused_block_id then
    candidates[#candidates + 1] = w.focused_block_id
  end
  for _, layer in ipairs(w.layers or {}) do
    for _, b in ipairs(layer.blocks or {}) do
      if b.creator_name == "com.superlogical.terminal" then
        local seen = false
        for _, c in ipairs(candidates) do
          if c == b.block_id then
            seen = true
            break
          end
        end
        if not seen then
          candidates[#candidates + 1] = b.block_id
        end
      end
    end
  end
  for _, bid in ipairs(candidates) do
    local ok, r = pcall(function()
      return rex.block(bid):pwd{}
    end)
    if ok and r and r.pwd and r.pwd ~= "" then
      local root = git_root(strip_file_url(r.pwd))
      if root then
        return root
      end
    end
  end
  return nil
end

local function get_block_cwd(block_id)
  local ok, r = pcall(function()
    return rex.block(block_id):call("cwd", {})
  end)
  if ok and type(r) == "table" and type(r.cwd) == "string" then
    return r.cwd
  end
  return nil
end

local function set_block_cwd(block_id, cwd)
  local ok, err = pcall(function()
    return rex.block(block_id):call("set_cwd", { cwd = cwd })
  end)
  if not ok then
    rex.log("im.sush.diff: set_cwd failed: " .. tostring(err))
  end
  return ok
end

local function sync_block_cwd(block_id, requested)
  if not requested or requested == "" then
    return
  end
  local cur = get_block_cwd(block_id)
  if cur ~= requested then
    set_block_cwd(block_id, requested)
  end
end

local function refresh_block(session_id, block_id)
  local payload = {
    key = "key_r",
    mods = "",
    consumed_mods = "",
    text = "r",
    unshifted_codepoint = 114,
    composing = false,
    action = "press",
  }
  pcall(function()
    rex.call("block.event", {
      session_id = session_id,
      block_id = block_id,
      event = { type = "key", payload = payload },
    })
  end)
end

local function pick_anchor(window)
  local focused = nil
  local first_terminal = nil
  local first_other = nil
  for _, layer in ipairs(window.layers or {}) do
    if layer.kind == "tiled" then
      for _, b in ipairs(layer.blocks or {}) do
        if b.flavor ~= FLAVOR then
          if b.block_id == window.focused_block_id then
            focused = b.block_id
          elseif b.creator_name == "com.superlogical.terminal" and not first_terminal then
            first_terminal = b.block_id
          elseif not first_other then
            first_other = b.block_id
          end
        end
      end
    end
  end
  return focused or first_terminal or first_other
end

local function create_split(session_id, window, cwd, focus)
  local anchor = pick_anchor(window)
  local args = {
    session_id = session_id,
    direction = "horizontal",
    side = "after",
    ratio = SPLIT_RATIO,
    focus = focus,
    layout = {
      block = {
        flavor = FLAVOR,
        label = "Review",
        options = { cwd = cwd },
      },
    },
  }
  if anchor then
    args.anchor_id = anchor
  else
    args.window_id = window.window_id
  end
  local r, e = rex.session.new_split(args)
  if not r then
    error(tostring(e or "failed to open diff review"))
  end
end

rex.action{
  name = "toggle_diff_review",
  title = "Diff Review: Toggle",
  category = "Rex Blocks",
  description = "Show or focus the Review pane on the right for the current repository.",
  keywords = "diff review git changes comments",
  args = { cwd = "string?" },
  run = function(ctx, args)
    local sid = ctx.session_id
    if not sid then
      error("no session in context")
    end
    local view, err = rex.session.view{ session_id = sid }
    if not view then
      error(tostring(err or "session.view failed"))
    end
    local w = find_active_window(view)
    if not w then
      error("no active window")
    end
    local requested = resolve_cwd(ctx, args)
    local floating, tiled = find_diff_blocks(w)
    if floating then
      sync_block_cwd(floating.block.block_id, requested)
      if floating.layer.state == "minimized" then
        local r, e = rex.session.set_layer_state{
          session_id = sid,
          layer_id = floating.layer.layer_id,
          state = "normal",
          focus = true,
        }
        if not r then error(tostring(e)) end
        refresh_block(sid, floating.block.block_id)
      elseif w.focused_block_id == floating.block.block_id then
        local r, e = rex.session.set_layer_state{
          session_id = sid,
          layer_id = floating.layer.layer_id,
          state = "minimized",
        }
        if not r then error(tostring(e)) end
      else
        local r, e = rex.session.set_layer_state{
          session_id = sid,
          layer_id = floating.layer.layer_id,
          state = "normal",
          focus = true,
        }
        if not r then error(tostring(e)) end
        refresh_block(sid, floating.block.block_id)
      end
      return
    end
    if tiled then
      sync_block_cwd(tiled.block_id, requested)
      local r, e = rex.session.focus_block{
        session_id = sid,
        block_id = tiled.block_id,
      }
      if not r then error(tostring(e)) end
      refresh_block(sid, tiled.block_id)
      return
    end
    local cwd = requested
    if not cwd then
      error("not a git repository (or pass cwd)")
    end
    create_split(sid, w, cwd, true)
  end,
}

rex.action{
  name = "open_diff_review",
  title = "Diff Review: Open",
  category = "Rex Blocks",
  description = "Open or refresh the diff review for a repository without stealing focus.",
  keywords = "diff review git changes completion",
  args = { cwd = "string?" },
  run = function(ctx, args)
    local sid = ctx.session_id
    if not sid then
      error("no session in context")
    end
    local cwd = resolve_cwd(ctx, args)
    if not cwd then
      error("not a git repository (or pass cwd)")
    end
    local view, err = rex.session.view{ session_id = sid }
    if not view then
      error(tostring(err or "session.view failed"))
    end
    local w = find_active_window(view)
    if not w then
      error("no active window")
    end
    local floating, tiled = find_diff_blocks(w)
    if floating then
      sync_block_cwd(floating.block.block_id, cwd)
      if floating.layer.state == "minimized" then
        local r, e = rex.session.set_layer_state{
          session_id = sid,
          layer_id = floating.layer.layer_id,
          state = "normal",
        }
        if not r then error(tostring(e)) end
      end
      refresh_block(sid, floating.block.block_id)
      return
    end
    if tiled then
      sync_block_cwd(tiled.block_id, cwd)
      refresh_block(sid, tiled.block_id)
      return
    end
    create_split(sid, w, cwd, false)
  end,
}

rex.bind("alt+cmd+d", "toggle_diff_review")
