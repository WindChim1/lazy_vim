---@diagnostic disable: undefined-field, inject-field
local ffi = require("ffi")
local bit = require("bit")

ffi.cdef([[
  void *GetForegroundWindow(void);
  int IsWindow(void *hwnd);
  unsigned long GetWindowThreadProcessId(void *hwnd, unsigned long *process_id);
  typedef struct {
    unsigned long cbSize;
    unsigned long flags;
    void *hwndActive;
    void *hwndFocus;
    void *hwndCapture;
    void *hwndMenuOwner;
    void *hwndMoveSize;
    void *hwndCaret;
    long left, top, right, bottom;
  } NvimIMEThreadInfo;
  int GetGUIThreadInfo(unsigned long thread_id, NvimIMEThreadInfo *info);
  void *ImmGetDefaultIMEWnd(void *hwnd);
  intptr_t SendMessageTimeoutW(void *hwnd, unsigned int msg, uintptr_t wparam,
    intptr_t lparam, unsigned int flags, unsigned int timeout, uintptr_t *result);
  int GetUserNameW(uint16_t *buffer, unsigned long *size);
  void *CreateFileW(const uint16_t *name, unsigned long access, unsigned long share,
    void *security, unsigned long disposition, unsigned long flags, void *template_file);
  int WriteFile(void *handle, const void *buffer, unsigned long size,
    unsigned long *written, void *overlapped);
  int ReadFile(void *handle, void *buffer, unsigned long size,
    unsigned long *read, void *overlapped);
  int CloseHandle(void *handle);
  int WaitNamedPipeW(const uint16_t *name, unsigned long timeout);
  unsigned long GetLastError(void);
  typedef struct {
    uintptr_t Internal;
    uintptr_t InternalHigh;
    unsigned long Offset;
    unsigned long OffsetHigh;
    void *hEvent;
  } NvimOverlapped;
  void *CreateEventW(void *security, int manual_reset, int initial_state, const uint16_t *name);
  int ResetEvent(void *handle);
  unsigned long WaitForSingleObject(void *handle, unsigned long milliseconds);
  int CancelIo(void *handle);
  int GetOverlappedResult(void *handle, NvimOverlapped *overlapped,
    unsigned long *transferred, int wait);
  void *CreateToolhelp32Snapshot(unsigned long flags, unsigned long process_id);
  typedef struct {
    unsigned long dwSize;
    unsigned long th32ModuleID;
    unsigned long th32ProcessID;
    unsigned long GlblcntUsage;
    unsigned long ProccntUsage;
    void *modBaseAddr;
    unsigned long modBaseSize;
    void *hModule;
    uint16_t szModule[256];
    uint16_t szExePath[260];
  } NvimModuleEntry32W;
  int Module32FirstW(void *snapshot, NvimModuleEntry32W *entry);
  int Module32NextW(void *snapshot, NvimModuleEntry32W *entry);
]])

local user32 = ffi.load("user32")
local imm32 = ffi.load("imm32")
local kernel32 = ffi.load("kernel32")
local advapi32 = ffi.load("advapi32")

local M = {}
local window
local INVALID_HANDLE = ffi.cast("void *", -1)
-- ime.lua 读它决定写失败后的退避时长；随当前后端更新。
M.retry_delay = 2000

-- vim.g.ime_debug = true 时打印各阶段耗时, 用于定位模式切换延迟。
local function debug_timing(label, started)
  if not vim.g.ime_debug then
    return
  end
  local elapsed = (vim.uv.hrtime() - started) / 1e6
  vim.schedule(function()
    vim.notify(("[ime] %s %.1fms"):format(label, elapsed), vim.log.levels.INFO)
  end)
end

--------------------------------------------------------------------------
-- IMM32 后端：适合把 IMC open 位当中英文绝对开关的输入法（如青简）。
--------------------------------------------------------------------------

local imm = {}
local imm_failures = 0
local imm_unsupported = false

local function ime_window(force)
  if not (force or M.active()) then
    return
  end
  local info = ffi.new("NvimIMEThreadInfo")
  info.cbSize = ffi.sizeof(info)
  local thread = user32.GetWindowThreadProcessId(window, nil)
  local target = window
  if user32.GetGUIThreadInfo(thread, info) ~= 0 and info.hwndFocus ~= ffi.NULL then
    target = info.hwndFocus
  end
  local hwnd = imm32.ImmGetDefaultIMEWnd(target)
  if hwnd ~= ffi.NULL then
    return hwnd
  end
end

local function control(hwnd, command, value)
  local result = ffi.new("uintptr_t[1]")
  -- WM_IME_CONTROL; abort rather than hanging on an unresponsive terminal.
  if user32.SendMessageTimeoutW(hwnd, 0x0283, command, value or 0, 0x0002, 30, result) == 0 then
    return nil
  end
  return tonumber(result[0])
end

function imm.get(force)
  if imm_unsupported then
    return
  end
  local hwnd = ime_window(force)
  if not hwnd then
    return
  end
  local open = control(hwnd, 0x0005)
  if open == nil then
    return
  end
  local conversion = control(hwnd, 0x0001)
  if conversion == nil then
    return
  end
  return { open = open ~= 0, conversion = conversion }
end

function imm.set(state, force)
  if imm_unsupported then
    return false
  end
  local hwnd = ime_window(force)
  if not hwnd then
    return
  end
  if state.open then
    if control(hwnd, 0x0006, 1) ~= 0 then
      return false
    end
    if control(hwnd, 0x0002, state.conversion) ~= 0 then
      return false
    end
  else
    if control(hwnd, 0x0002, state.conversion) ~= 0 then
      return false
    end
    if control(hwnd, 0x0006, 0) ~= 0 then
      return false
    end
  end
  -- 某些输入法(如青简)应用 IMC 命令较慢, 立即读回可能还是旧状态。
  -- 带重试地验证, 避免竞态把"实际成功"误判为失败。
  for _ = 1, 4 do
    local actual = imm.get(force)
    if actual ~= nil and imm.equal(state, actual) then
      imm_failures = 0
      return true
    end
    vim.uv.sleep(30)
  end
  -- 读回始终不一致说明该输入法不认 IMC 的 open/conversion 语义
  -- (例如小狼毫: IMC_SETOPENSTATUS 只是翻转 ascii_mode 且 open 恒为真)。
  -- 继续写会周期性翻转中英文并覆盖手动切换, 因此直接停用该后端。
  imm_failures = imm_failures + 1
  if imm_failures >= 2 then
    imm_unsupported = true
  end
  return false
end

function imm.english(state)
  return { open = false, conversion = bit.band(state.conversion, bit.bnot(1)) }
end

-- 青简的 conversion 恒为 0, 不能用 conv&1 判断中文; 两种输入法都以
-- open 位作为中英文开关, 因此只看 open。
function imm.toggle(state)
  if state.open then
    return imm.english(state)
  end
  return { open = true, conversion = bit.bor(state.conversion, 1) }
end

function imm.equal(a, b)
  return a.open == b.open and a.conversion == b.conversion
end

--------------------------------------------------------------------------
-- 小狼毫(Rime/Weasel) 后端：通过 WeaselServer 的命名管道绝对设置 ascii_mode。
-- 不依赖注册表、安装路径或 weasel.yaml, 换电脑只需同步 nvim 配置。
--------------------------------------------------------------------------

-- 见 weasel/include/WeaselIPC.h 与 include/resource.h
local WEASEL_IPC_TRAY_COMMAND = 0x8000 + 13
local WEASEL_TRAY_ENABLE_ASCII = 40013
local WEASEL_TRAY_DISABLE_ASCII = 40014
local WEASEL_PIPE_SUFFIX = "\\WeaselNamedPipe"
local PIPE_MESSAGE_SIZE = 12 -- struct PipeMessage { Msg, wParam, lParam }
local GENERIC_READ_WRITE = 0xC0000000 -- GENERIC_READ | GENERIC_WRITE
local FILE_FLAG_OVERLAPPED = 0x40000000
local OPEN_EXISTING = 3
local ERROR_PIPE_BUSY = 231
local ERROR_FILE_NOT_FOUND = 2
local ERROR_IO_PENDING = 997
-- 连接常驻：每次模式切换都新建连接会撞上服务端 accept 循环的空窗, 而且过早
-- 断开可能让服务端丢掉还没读的请求。写请求不等待响应, 响应异步回收。
local CONNECT_WAIT_MS = 50
local STALE_RESPONSE_MS = 1500

-- 管道本身读不到 ascii_mode, 只能维护本进程内的期望状态。
local rime_ascii = false

local function ascii_utf16(text)
  return (text:gsub(".", function(char)
    return char .. "\0"
  end))
end

local function pipe_path()
  local size = ffi.new("unsigned long[1]", 256)
  local name = ffi.new("uint16_t[256]")
  if advapi32.GetUserNameW(name, size) == 0 or size[0] <= 1 then
    return
  end
  local user = ffi.string(name, (size[0] - 1) * 2)
  local raw = ascii_utf16("\\\\.\\pipe\\") .. user .. ascii_utf16(WEASEL_PIPE_SUFFIX)
  local count = math.floor(#raw / 2)
  local path = ffi.new("uint16_t[?]", count + 1)
  ffi.copy(path, raw, #raw)
  path[count] = 0
  return path
end

local function weasel_connect(path)
  -- overlapped：不阻塞 Neovim 的关键。
  return kernel32.CreateFileW(path, GENERIC_READ_WRITE, 0, nil, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, nil)
end

local pipe = { handle = nil, write_event = nil, read_event = nil, read = nil }

-- 探测用的一次性连接（不等待, 否则没装小狼毫的机器每次探测都白等）。
local function weasel_available()
  if pipe.handle ~= nil then
    return true
  end
  local path = pipe_path()
  if not path then
    return false
  end
  local handle = weasel_connect(path)
  if handle == nil or handle == INVALID_HANDLE then
    return false
  end
  kernel32.CloseHandle(handle)
  return true
end

local function pipe_close()
  if pipe.handle ~= nil then
    if pipe.read ~= nil then
      kernel32.CancelIo(pipe.handle)
    end
    kernel32.CloseHandle(pipe.handle)
    pipe.handle = nil
  end
  if pipe.write_event ~= nil then
    kernel32.CloseHandle(pipe.write_event)
    pipe.write_event = nil
  end
  if pipe.read_event ~= nil then
    kernel32.CloseHandle(pipe.read_event)
    pipe.read_event = nil
  end
  pipe.read = nil
end

local function pipe_open()
  local path = pipe_path()
  if not path then
    return false
  end
  local handle = weasel_connect(path)
  if handle == nil or handle == INVALID_HANDLE then
    -- 服务端 accept 循环在两次连接之间可能短暂没有可用实例。
    local err = kernel32.GetLastError()
    if
      (err == ERROR_PIPE_BUSY or err == ERROR_FILE_NOT_FOUND)
      and kernel32.WaitNamedPipeW(path, CONNECT_WAIT_MS) ~= 0
    then
      handle = weasel_connect(path)
    end
  end
  if handle == nil or handle == INVALID_HANDLE then
    return false
  end
  local write_event = kernel32.CreateEventW(nil, 1, 0, nil)
  local read_event = kernel32.CreateEventW(nil, 1, 0, nil)
  if write_event == nil or read_event == nil then
    if write_event ~= nil then
      kernel32.CloseHandle(write_event)
    end
    if read_event ~= nil then
      kernel32.CloseHandle(read_event)
    end
    kernel32.CloseHandle(handle)
    return false
  end
  pipe.handle, pipe.write_event, pipe.read_event = handle, write_event, read_event
  return true
end

-- 非阻塞地收尾上一次读；响应迟迟不来就丢掉这条连接，下次发送时重连。
local function pipe_reap()
  local pending = pipe.read
  if pending == nil or pipe.handle == nil then
    return
  end
  if kernel32.WaitForSingleObject(pipe.read_event, 0) == 0 then
    kernel32.GetOverlappedResult(pipe.handle, pending.overlapped, pending.transferred, 0)
    pipe.read = nil
  elseif vim.uv.now() - pending.started > STALE_RESPONSE_MS then
    pipe_close()
  end
end

local function pipe_debug(label, sent, err, transferred)
  if not vim.g.ime_debug then
    return
  end
  local text = ("[ime] %s sent=%s err=%s transferred=%s handle=%s pending_read=%s"):format(
    label,
    tostring(sent),
    tostring(err),
    tostring(transferred),
    tostring(pipe.handle ~= nil),
    tostring(pipe.read ~= nil)
  )
  vim.schedule(function()
    vim.notify(text, vim.log.levels.INFO)
  end)
end

-- 写 12 字节请求并挂一个异步读：不等待响应, 模式切换几乎零开销。
local function pipe_send(command, wparam, lparam)
  pipe_reap()
  if pipe.handle == nil and not pipe_open() then
    pipe_debug("send/open-failed", false, kernel32.GetLastError(), 0)
    return false
  end
  local request = ffi.new("unsigned long[3]", command, wparam, lparam)
  local transferred = ffi.new("unsigned long[1]")
  local write = ffi.new("NvimOverlapped")
  write.hEvent = pipe.write_event
  kernel32.ResetEvent(pipe.write_event)
  local sent = kernel32.WriteFile(pipe.handle, request, PIPE_MESSAGE_SIZE, transferred, write) ~= 0
  local err = sent and 0 or kernel32.GetLastError()
  if not sent and err == ERROR_IO_PENDING then
    sent = kernel32.GetOverlappedResult(pipe.handle, write, transferred, 1) ~= 0
    err = sent and 0 or kernel32.GetLastError()
  end
  pipe_debug("send/write", sent, err, transferred[0])
  if not sent or transferred[0] ~= PIPE_MESSAGE_SIZE then
    pipe_close()
    return false
  end
  if pipe.read == nil then
    local read = {
      overlapped = ffi.new("NvimOverlapped"),
      transferred = ffi.new("unsigned long[1]"),
      buffer = ffi.new("uint8_t[4096]"),
      started = vim.uv.now(),
    }
    read.overlapped.hEvent = pipe.read_event
    kernel32.ResetEvent(pipe.read_event)
    local received = kernel32.ReadFile(pipe.handle, read.buffer, 4096, read.transferred, read.overlapped) ~= 0
    if not received and kernel32.GetLastError() == ERROR_IO_PENDING then
      pipe.read = read
    end
  end
  return true
end

local rime = {}

function rime.get()
  return { ascii = rime_ascii }
end

function rime.set(state)
  local id = state.ascii and WEASEL_TRAY_ENABLE_ASCII or WEASEL_TRAY_DISABLE_ASCII
  local started = vim.uv.hrtime()
  local ok = pipe_send(WEASEL_IPC_TRAY_COMMAND, id, 0)
  if not ok then
    -- 服务端重启或连接失效：重连后再发一次(命令是绝对语义, 重复无副作用)。
    pipe_close()
    ok = pipe_send(WEASEL_IPC_TRAY_COMMAND, id, 0)
  end
  debug_timing("pipe", started)
  if not ok then
    return false
  end
  rime_ascii = state.ascii and true or false
  return true
end

function rime.english()
  return { ascii = true }
end

function rime.toggle(state)
  return { ascii = not state.ascii }
end

function rime.equal(a, b)
  return a.ascii == b.ascii
end

-- 写失败多半只是服务端 accept 循环短暂没有实例, 下一次轮询就能补上,
-- 不必像 IMM32 那样退避 2 秒(那会让 Normal 模式卡在中文里)。
rime.retry_delay = 300

--------------------------------------------------------------------------
-- 后端选择
--------------------------------------------------------------------------

local backend
local last_detect = 0

local function module_patterns()
  local configured = vim.g.ime_rime_modules
  if type(configured) == "table" and #configured > 0 then
    return configured
  end
  if type(configured) == "string" and configured ~= "" then
    return { configured }
  end
  return { "weasel" }
end

-- 小狼毫是纯 TSF 输入法, weasel.dll 会被加载进宿主终端进程。
-- 结果按 PID 缓存几秒：模块快照要跨进程读 PEB, 每次模式切换都做会拖慢响应。
local scan_pid, scan_result, scan_at

local function weasel_module_loaded()
  if window == nil or window == ffi.NULL then
    return false
  end
  local pid = ffi.new("unsigned long[1]")
  if user32.GetWindowThreadProcessId(window, pid) == 0 then
    return false
  end
  local now = vim.uv.now()
  if scan_pid == pid[0] and now - scan_at < 3000 then
    return scan_result
  end
  local found = false
  local snapshot = kernel32.CreateToolhelp32Snapshot(0x00000008, pid[0]) -- TH32CS_SNAPMODULE
  if snapshot ~= nil and snapshot ~= INVALID_HANDLE then
    local entry = ffi.new("NvimModuleEntry32W")
    entry.dwSize = ffi.sizeof(entry)
    local patterns = module_patterns()
    if kernel32.Module32FirstW(snapshot, entry) ~= 0 then
      repeat
        local name = ffi.string(ffi.cast("const char *", entry.szModule), 512):match("^[^%z]*"):lower()
        for _, pattern in ipairs(patterns) do
          if name:find(tostring(pattern):lower(), 1, true) then
            found = true
          end
        end
      until found or kernel32.Module32NextW(snapshot, entry) == 0
    end
    kernel32.CloseHandle(snapshot)
  end
  scan_pid, scan_result, scan_at = pid[0], found, now
  return found
end

local function detect()
  local forced = vim.g.ime_backend
  if forced == "off" then
    return nil
  end
  if forced == "rime" then
    return weasel_available() and rime or nil
  end
  if forced == "imm32" then
    return imm_unsupported and nil or imm
  end
  -- 只要小狼毫在当前窗口进程里加载着, 就绝不走 IMM32: 它的
  -- IMC_SETOPENSTATUS 只会翻转 ascii_mode(读回恒为 open), 写进去等于
  -- 周期性把输入法翻面并覆盖手动切换。管道暂时连不上时 rime.set 会重试。
  if weasel_module_loaded() then
    return rime
  end
  -- IMM32 已确认不生效但小狼毫服务在跑: 多半是 rime 系衍生输入法, 改走管道。
  if imm_unsupported then
    return weasel_available() and rime or nil
  end
  return imm
end

local function set_backend(value)
  backend = value
  M.retry_delay = (value and value.retry_delay) or 2000
end

local function refresh()
  local now = vim.uv.now()
  -- 显式指定后端时不做节流，改 vim.g.ime_backend 立即生效。
  if backend ~= nil and vim.g.ime_backend == nil and now - last_detect < 200 then
    return
  end
  local started = vim.uv.hrtime()
  set_backend(detect())
  last_detect = now
  debug_timing("detect", started)
end

local detected_window

function M.attach()
  local current = user32.GetForegroundWindow()
  local changed = current ~= detected_window
  window = current
  -- 后端只取决于"宿主进程里有没有小狼毫", 窗口没变就不必重新探测：
  -- 之前每次模式切换都探测一遍, 是延迟的来源之一。
  if changed or backend == nil or vim.g.ime_backend ~= nil then
    detected_window = current
    refresh()
  else
    pipe_reap()
  end
end

function M.active()
  pipe_reap()
  return window ~= nil and window ~= ffi.NULL and user32.GetForegroundWindow() == window
end

function M.detach()
  pipe_close()
end

-- 状态对象的形状决定它属于哪个后端；后端在两次调用之间可能被重新探测，
-- 因此按形状分发，避免把 {ascii=...} 交给 IMM32 后端（或反之）。
local function pick(state)
  if type(state) == "table" then
    if state.ascii ~= nil then
      return rime
    end
    if state.open ~= nil then
      return imm
    end
  end
  return backend or imm
end

function M.get(force)
  if backend == nil then
    return
  end
  return backend.get(force)
end

function M.set(state, force)
  if backend == nil then
    return false
  end
  if pick(state) ~= backend then
    -- 后端已切换：先重新探测，绝不用错误的后端去写输入法。
    set_backend(detect())
    last_detect = vim.uv.now()
    if backend == nil or pick(state) ~= backend then
      return false
    end
  end
  local ok = backend.set(state, force)
  if not ok and backend == imm and imm_unsupported then
    set_backend(detect())
    last_detect = vim.uv.now()
  end
  return ok
end

function M.english(state)
  return pick(state).english(state)
end

function M.toggle(state)
  return pick(state).toggle(state)
end

function M.equal(a, b)
  return pick(a).equal(a, b)
end

function M.backend_name()
  if backend == rime then
    return "rime"
  end
  if backend == imm then
    return "imm32"
  end
  return "off"
end

return M
