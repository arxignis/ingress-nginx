local cjson = require("cjson.safe")

local worker_module = "resty.arxignis.worker"
local original_ngx = ngx

local function reset_module()
  package.loaded[worker_module] = nil
end

local function new_fake_queue()
  local storage = {}

  local queue = {}

  function queue:rpush(key, value)
    local list = storage[key]
    if not list then
      list = {}
      storage[key] = list
    end
    list[#list + 1] = value
    return #list
  end

  function queue:lpop(key)
    local list = storage[key]
    if not list or #list == 0 then
      return nil
    end
    local value = table.remove(list, 1)
    return value
  end

  function queue:lpush(key, value)
    local list = storage[key]
    if not list then
      list = {}
      storage[key] = list
    end
    table.insert(list, 1, value)
    return #list
  end

  function queue:length(key)
    local list = storage[key]
    if not list then
      return 0
    end
    return #list
  end

  function queue:items(key)
    return storage[key]
  end

  return queue
end

local function mock_ngx(opts)
  opts = opts or {}
  local mock = {}

  mock.shared = opts.shared or {}
  mock.log = opts.log or function() end
  mock.WARN = "warn"
  mock.ERR = "err"
  mock.timer = opts.timer or { every = function() return true end }

  if original_ngx then
    setmetatable(mock, { __index = original_ngx })
  end

  _G.ngx = mock
end

describe("resty.arxignis.worker", function()
  after_each(function()
    reset_module()
    _G.ngx = original_ngx
  end)

  it("enqueues events into shared queue", function()
    local queue = new_fake_queue()
    mock_ngx({ shared = { arxignis_queue = queue } })

    local worker = require(worker_module).new({
      queue = queue,
      client = { send = function() return true end },
    })

    local len, err = worker:enqueue({ id = 1 }, { idempotency_key = "key-1" })
    assert.is_nil(err)
    assert.same(1, len)
    assert.same(1, queue:length("filter_events"))
  end)

  it("flushes queued events and invokes filter client", function()
    local queue = new_fake_queue()
    mock_ngx({ shared = { arxignis_queue = queue }, log = function() end })

    local sent = {}
    local client = {
      send = function(_, event, opts)
        table.insert(sent, { event = event, opts = opts })
        return { status = 200 }, nil
      end,
    }

    local worker = require(worker_module).new({
      queue = queue,
      client = client,
      batch_size = 5,
    })

    queue:rpush("filter_events", cjson.encode({ event = { id = 1 }, opts = { idempotency_key = "key-1" } }))
    queue:rpush("filter_events", cjson.encode({ event = { id = 2 }, opts = { idempotency_key = "key-2" } }))

    local processed, err = worker:flush_once()

    assert.is_nil(err)
    assert.same(2, processed)
    assert.same(0, queue:length("filter_events"))
    assert.same(2, #sent)
    assert.same(1, sent[1].event.id)
    assert.same("key-1", sent[1].opts.idempotency_key)
  end)

  it("requeues event when send fails", function()
    local queue = new_fake_queue()

    mock_ngx({ shared = { arxignis_queue = queue }, log = function() end })

    local attempts = 0
    local client = {
      send = function()
        attempts = attempts + 1
        return nil, "boom"
      end,
    }

    local worker = require(worker_module).new({
      queue = queue,
      client = client,
      batch_size = 3,
    })

    queue:rpush("filter_events", cjson.encode({ event = { id = 42 }, opts = { idempotency_key = "key-42" } }))

    local processed, err = worker:flush_once()

    assert.is_nil(err)
    assert.same(0, processed)
    assert.same(1, queue:length("filter_events"))
    assert.same(1, attempts)
  end)

  it("starts flush timer using ngx.timer.every", function()
    local queue = new_fake_queue()
    local timer_args

    mock_ngx({
      shared = { arxignis_queue = queue },
      log = function() end,
      timer = {
        every = function(interval, handler, worker)
          timer_args = { interval = interval, handler = handler, worker = worker }
          return true
        end,
      },
    })

    local worker = require(worker_module).new({
      queue = queue,
      client = { send = function() return true end },
      flush_interval = 2,
    })

    local ok, err = worker:start_flush_timer()

    assert.is_nil(err)
    assert.is_true(ok)
    assert.same(2, timer_args.interval)
    assert.is_function(timer_args.handler)
    assert.equal(worker, timer_args.worker)
  end)
end)
