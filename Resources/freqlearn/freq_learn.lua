-- freq_learn.lua
-- 选择记忆 + 候选置顶（lua_filter）
--
-- 为什么用这套机制（已逐条核对 librime / librime-lua 源码）：
--   1) Context::Commit() 里先触发 commit_notifier_(this)，之后才 Clear()。
--      因此回调里 ctx.input / ctx:get_commit_text() 仍然有效，能拿到
--      「输入码 → 被选中的词」这一对。
--   2) lua_filter 的 func(input, env) 运行在 coroutine 中，可 yield 重排候选流。
--   3) librime-lua 用 luaL_openlibs 打开标准库，io 可用，可把记忆落盘到
--      用户数据目录，重启/重开键盘后不丢。
--
-- 之前那版用 Memory:memorize 是错的：LuaMemory::Memorize 在 librime-lua 里
-- 没有任何调用点，回调永远不会被触发。
--
-- 挂载（<schema>.custom.yaml）：
--   patch:
--     engine/filters/+:
--       - lua_filter@*freq_learn
--
-- 记忆文件：<user_data_dir>/freq_learn_mem.txt
-- 调试日志：<user_data_dir>/freq_learn.log

local M = {}

local MIN_COUNT = 2  -- 同一输入码下被选中达到该次数后置顶
local DEBUG = false  -- 排查时改为 true，会写 freq_learn.log

-- 从 package.path 反推 user_dir：librime-lua 会把 <user_dir>/lua/?.lua 放在最前
local function detect_user_dir()
  local p = package.path
  if type(p) ~= "string" then return nil end
  local d = p:match("^(.-)[/\\]lua[/\\]%?%.lua")
  if d and #d > 0 then return d end
  return nil
end

local dir_cache
local function udir()
  if dir_cache == nil then
    dir_cache = detect_user_dir() or false
  end
  return dir_cache or nil
end

local function append_log(msg)
  if not DEBUG then return end
  local d = udir()
  if not d then return end
  pcall(function()
    local f = io.open(d .. "/freq_learn.log", "a")
    if f then
      f:write(os.date("%Y-%m-%d %H:%M:%S"), " ", msg, "\n")
      f:close()
    end
  end)
end

local function load_mem()
  local mem = {}
  local d = udir()
  if not d then return mem end
  pcall(function()
    local f = io.open(d .. "/freq_learn_mem.txt", "r")
    if not f then return end
    for line in f:lines() do
      local count, code, text = line:match("^(%d+)\t([^\t]*)\t(.+)$")
      if count and code and text then
        local t = mem[code]
        if not t then t = {}; mem[code] = t end
        t[text] = tonumber(count) or 0
      end
    end
    f:close()
  end)
  return mem
end

local function save_mem(mem)
  local d = udir()
  if not d then return end
  pcall(function()
    local f = io.open(d .. "/freq_learn_mem.txt", "w")
    if not f then return end
    for code, t in pairs(mem) do
      for text, count in pairs(t) do
        f:write(tostring(count), "\t", code, "\t", text, "\n")
      end
    end
    f:close()
  end)
end

function M.init(env)
  env.mem = load_mem()
  append_log("init user_dir=" .. tostring(udir()))
  local ctx = env.engine and env.engine.context
  if not ctx then
    append_log("init: no context")
    return
  end
  if not ctx.commit_notifier then
    append_log("init: no commit_notifier")
    return
  end
  local ok, conn = pcall(function()
    return ctx.commit_notifier:connect(function(c)
      pcall(function()
        local code = c.input
        local text = c:get_commit_text()
        if (not text or text == "") and c.get_selected_candidate then
          local cand = c:get_selected_candidate()
          if cand then text = cand.text end
        end
        if not code or code == "" or not text or text == "" then
          append_log("commit skip code=" .. tostring(code) .. " text=" .. tostring(text))
          return
        end
        local t = env.mem[code]
        if not t then t = {}; env.mem[code] = t end
        t[text] = (t[text] or 0) + 1
        append_log("commit code=[" .. code .. "] text=[" .. text .. "] count=" .. tostring(t[text]))
        save_mem(env.mem)
      end)
    end)
  end)
  if ok then
    env.conn = conn
    append_log("init: connected")
  else
    append_log("init: connect failed")
  end
end

function M.func(input, env)
  local mem = env.mem
  local ctx = env.engine and env.engine.context
  local code = ctx and ctx.input or nil
  local t = (mem and code) and mem[code] or nil
  if not t or next(t) == nil then
    for cand in input:iter() do
      yield(cand)
    end
    return
  end

  -- 命中记忆的候选才需要重排，其余保持原序
  local list = {}
  local i = 0
  for cand in input:iter() do
    i = i + 1
    local cnt = t[cand.text] or 0
    local hit = (cnt >= MIN_COUNT) and 1 or 0
    list[i] = {
      cand = cand,
      hit = hit,
      -- 未达阈值的候选不参与按次数排序，保证它们严格维持原序
      cnt = (hit == 1) and cnt or 0,
      i = i,
    }
  end
  table.sort(list, function(a, b)
    if a.hit ~= b.hit then return a.hit > b.hit end
    if a.cnt ~= b.cnt then return a.cnt > b.cnt end
    return a.i < b.i
  end)
  for _, it in ipairs(list) do
    yield(it.cand)
  end
end

function M.fini(env)
  if env.conn then
    pcall(function() env.conn:disconnect() end)
    env.conn = nil
  end
end

return M
