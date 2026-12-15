-- freq_learn.lua
-- 自学习调频：用户每次上屏某个词条，就给它的用户词典计数 +BOOST，
-- 使再次输入相同编码时，该词因 commits 累加而排到候选前面，
-- 实现「选几次就记住、候选前移」。
--
-- 原理（已查证 librime 源码）：
--   UserDictionary::UpdateEntry(entry, commits, prefix) 内部是 v.commits += commits（累加）；
--   用户词权重 = log(commits / tick) + 时间衰减。原生 Rime 每选一次只 +1，
--   又被全局 tick 稀释，所以肉眼看不到前移。这里每次上屏额外 +BOOST，
--   几次之后该词权重明显高于同编码的其他候选，自然前移并保持。
--
-- 实现方式：librime-lua 官方推荐的 Memory:memorize 回调。
--   上屏时引擎对每个可学习的词组调用回调，commit:get() 给出完整 DictEntry
--   （含 custom_code 编码与 code），直接 update_userdict 累加计数即可。
--
-- 挂载：方案 *.custom.yaml 中
--   patch:
--     engine/processors/+:
--       - lua_processor@*freq_learn

local M = {}
local BOOST = 3  -- 每次上屏累加的计数；越大前移越快

local function on_memorize(commit)
  local ok, entries = pcall(function() return commit:get() end)
  if not ok or not entries then return true end
  for _, entry in ipairs(entries) do
    -- 只累加有实际文本的词条
    local text = ""
    local okt, t = pcall(function() return entry.text end)
    if okt and t then text = t end
    if text ~= "" then
      pcall(function()
        M._mem:update_userdict(entry, BOOST, "")
      end)
    end
  end
  return true
end

function M.init(env)
  if not env.engine or not env.engine.schema then return end
  local ok, mem = pcall(function()
    return Memory(env.engine, env.engine.schema)
  end)
  if not ok or not mem then return end
  M._mem = mem
  pcall(function()
    mem:memorize(on_memorize)
  end)
end

function M.fini(env)
  if M._mem then
    pcall(function() M._mem:disconnect() end)
    M._mem = nil
  end
end

function M.func(key_event, env)
  -- 只注册 memorize 回调，不拦截任何按键
  return 2  -- kNoop
end

return M
