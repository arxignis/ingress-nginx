local cjson = require("cjson.safe")
local filter_client = require("resty.arxignis.filter")

local ngx = ngx
local setmetatable = setmetatable
local tostring = tostring
local type = type
local math_max = math.max

local QUEUE_DICT_NAME = "arxignis_queue"
local QUEUE_KEY = "filter_events"
local DEFAULT_BATCH_SIZE = 10
local DEFAULT_FLUSH_INTERVAL = 1

local _M = {}
_M.__index = _M

local current_worker

local function get_shared_queue()
  if not ngx or not ngx.shared then
    return nil
  end
  return ngx.shared[QUEUE_DICT_NAME]
end

local function log(level, ...)
  if ngx and ngx.log and level then
    ngx.log(level, ...)
  end
end

function _M.new(opts)
  opts = opts or {}

  local queue = opts.queue or get_shared_queue()

  local client = opts.client
  if not client then
    local api_url = opts.api_url or opts.ARXIGNIS_API_URL
    local api_key = opts.api_key or opts.ARXIGNIS_API_KEY

    client = filter_client.new({
      api_url = api_url,
      api_key = api_key,
      timeout = opts.timeout,
      ssl_verify = opts.ssl_verify,
      http_client_factory = opts.http_client_factory,
    })
  end

  local batch_size = opts.batch_size or DEFAULT_BATCH_SIZE
  if batch_size <= 0 then
    batch_size = DEFAULT_BATCH_SIZE
  end

  local self = {
    client = client,
    queue = queue,
    queue_key = opts.queue_key or QUEUE_KEY,
    batch_size = math_max(batch_size, 1),
    flush_interval = opts.flush_interval or DEFAULT_FLUSH_INTERVAL,
    _is_worker = true,
  }

  return setmetatable(self, _M)
end

function _M:get_queue()
  if self.queue then
    return self.queue
  end

  self.queue = get_shared_queue()
  return self.queue
end

local function enqueue_internal(self, event, opts)
  opts = opts or {}

  if type(event) ~= "table" then
    return nil, "event must be a table"
  end

  local queue = self:get_queue()
  if not queue or not queue.rpush then
    return nil, "arxignis_queue shared dict is not available"
  end

  local payload, encode_err = cjson.encode({
    event = event,
    opts = opts,
  })
  if not payload then
    return nil, "failed to encode queued event: " .. tostring(encode_err)
  end

  local len, push_err = queue:rpush(self.queue_key, payload)
  if not len then
    return nil, push_err or "failed to enqueue event"
  end

  return len, nil
end

local function is_worker(value)
  return type(value) == "table" and value._is_worker
end

function _M.enqueue(first, second, third)
  if is_worker(first) then
    return enqueue_internal(first, second, third)
  end

  local worker, err = _M.get_worker()
  if not worker then
    return nil, err
  end

  return enqueue_internal(worker, first, second)
end

function _M:flush_once()
  local queue = self:get_queue()
  if not queue or not queue.lpop then
    return nil, "arxignis_queue shared dict is not available"
  end

  local processed = 0

  for _ = 1, self.batch_size do
    local raw, err = queue:lpop(self.queue_key)
    if not raw then
      if err then
        return processed, err
      end
      break
    end

    local item, decode_err = cjson.decode(raw)
    if not item then
      log(ngx.WARN, "Arxignis: dropping invalid queue payload: ", tostring(decode_err))
      processed = processed + 1
    else
      local event_opts = item.opts or {}
      local _, send_err = self.client:send(item.event, event_opts)
      if send_err then
        log(ngx.ERR, "Arxignis: filter API send failed: ", tostring(send_err))
        if queue.lpush then
          queue:lpush(self.queue_key, raw)
        end
        break
      end
      processed = processed + 1
    end
  end

  return processed, nil
end

local function flush_timer_handler(premature, self)
  if premature then
    return
  end

  local ok, err = pcall(function()
    self:flush_once()
  end)

  if not ok then
    log(ngx.ERR, "Arxignis: flush timer errored: ", tostring(err))
  end
end

function _M:start_flush_timer()
  if not ngx or not ngx.timer or not ngx.timer.every then
    return nil, "ngx.timer.every is not available"
  end

  local ok, err = ngx.timer.every(self.flush_interval, flush_timer_handler, self)
  if not ok then
    return nil, err
  end

  return ok, nil
end

function _M.start_flush_timers(opts)
  local worker, err = _M.new(opts)
  if not worker then
    log(ngx.ERR, "Arxignis: failed to create worker: ", tostring(err))
    return nil, err
  end

  current_worker = worker

  local ok, timer_err = worker:start_flush_timer()
  if not ok then
    log(ngx.ERR, "Arxignis: failed to start flush timer: ", tostring(timer_err))
    current_worker = nil
    return nil, timer_err
  end

  return worker, nil
end

function _M.get_worker()
  if current_worker then
    return current_worker, nil
  end
  return nil, "worker not initialised"
end

return _M
