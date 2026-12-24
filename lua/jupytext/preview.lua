local uv = vim.uv

local M = {}

---@class jupytext.Preview
---@field buf integer
---@field ipynb string
---@field html? string rendered notebook with the reload script injected
---@field server? uv.uv_tcp_t
---@field port? integer
---@field clients table<uv.uv_tcp_t, true> open /events connections
---@field running boolean
---@field pending boolean
---@field stopped boolean
---@field autocmd? integer

---@type table<integer, jupytext.Preview>
local previews = {}

local reload_script = [[
<script>
(() => {
  const key = "jupytext-preview-scroll";
  const y = sessionStorage.getItem(key);
  if (y !== null) {
    sessionStorage.removeItem(key);
    addEventListener("load", () => scrollTo(0, Number(y)));
  }
  new EventSource("/events").onmessage = () => {
    sessionStorage.setItem(key, String(scrollY));
    location.reload();
  };
})();
</script>
]]

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "Jupytext" })
end

local function url(state)
  return ("http://127.0.0.1:%d/"):format(state.port)
end

-- Insert the reload script before the last </body>.
local function inject(html)
  local pos
  local start = 1
  while true do
    local s = html:find("</body>", start, true)
    if not s then
      break
    end
    pos, start = s, s + 1
  end
  if not pos then
    return html .. reload_script
  end
  return html:sub(1, pos - 1) .. reload_script .. html:sub(pos)
end

local function convert(ipynb, callback)
  local stdout, stderr = {}, {}
  local ok, job = pcall(vim.fn.jobstart, { "jupyter", "nbconvert", "--to", "html", "--stdout", ipynb }, {
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = function(_, data)
      stdout = data
    end,
    on_stderr = function(_, data)
      stderr = data
    end,
    on_exit = function(_, code)
      if code ~= 0 then
        notify("jupyter nbconvert failed: " .. table.concat(stderr, "\n"), vim.log.levels.ERROR)
        callback(nil)
      else
        callback(table.concat(stdout, "\n"))
      end
    end,
  })
  if not ok or job <= 0 then
    notify("Could not run `jupyter nbconvert`. Is it installed?", vim.log.levels.ERROR)
    callback(nil)
  end
end

local function close(handle)
  if not handle:is_closing() then
    handle:close()
  end
end

local function respond(client, status, content_type, body)
  client:write(
    table.concat({
      "HTTP/1.1 " .. status,
      "Content-Type: " .. content_type,
      "Content-Length: " .. #body,
      "Cache-Control: no-store",
      "Connection: close",
      "",
      body,
    }, "\r\n"),
    function()
      close(client)
    end
  )
end

-- Runs in a libuv callback: no nvim API calls in here.
local function on_connection(state)
  local client = uv.new_tcp()
  state.server:accept(client)
  local request = ""
  local handled = false

  client:read_start(function(err, chunk)
    if err or not chunk then
      state.clients[client] = nil
      close(client)
      return
    end
    if handled then
      return
    end
    request = request .. chunk
    if not request:find("\r\n\r\n", 1, true) then
      return
    end
    handled = true

    local method, path = request:match "^(%u+) (%S+)"
    path = path and (path:gsub("%?.*", ""))
    if method ~= "GET" then
      respond(client, "405 Method Not Allowed", "text/plain", "Method Not Allowed")
    elseif path == "/" then
      respond(client, "200 OK", "text/html; charset=utf-8", state.html)
    elseif path == "/events" then
      state.clients[client] = true
      client:write(table.concat({
        "HTTP/1.1 200 OK",
        "Content-Type: text/event-stream",
        "Cache-Control: no-store",
        "Connection: keep-alive",
        "",
        "",
      }, "\r\n"))
    else
      respond(client, "404 Not Found", "text/plain", "Not Found")
    end
  end)
end

local function start_server(state)
  local server = uv.new_tcp()
  local ok, err = server:bind("127.0.0.1", 0)
  if ok then
    ok, err = server:listen(16, function(listen_err)
      if not listen_err then
        on_connection(state)
      end
    end)
  end
  if not ok then
    close(server)
    return false, err
  end
  state.server = server
  state.port = server:getsockname().port
  return true
end

local function broadcast(state)
  for client in pairs(state.clients) do
    if client:is_closing() then
      state.clients[client] = nil
    else
      client:write "data: reload\n\n"
    end
  end
end

-- Render the notebook, then start the server (first run) or tell open pages to reload.
local function refresh(state)
  if state.running then
    state.pending = true
    return
  end
  state.running = true

  convert(state.ipynb, function(html)
    state.running = false
    if state.stopped then
      return
    end

    if html then
      state.html = inject(html)
      if state.server then
        broadcast(state)
      else
        local ok, err = start_server(state)
        if not ok then
          notify("Could not start preview server: " .. tostring(err), vim.log.levels.ERROR)
          M.stop(state.buf)
          return
        end
        vim.ui.open(url(state))
        notify("Previewing at " .. url(state))
      end
    elseif not state.server then
      M.stop(state.buf)
      return
    end

    if state.pending then
      state.pending = false
      refresh(state)
    end
  end)
end

function M.start(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local ipynb = vim.api.nvim_buf_get_name(buf)
  if not ipynb:match "%.ipynb$" then
    notify("Not a ipynb file", vim.log.levels.WARN)
    return
  end

  local state = previews[buf]
  if state then
    if state.port then
      vim.ui.open(url(state))
    end
    return
  end

  state = { buf = buf, ipynb = ipynb, clients = {}, running = false, pending = false, stopped = false }
  previews[buf] = state
  state.autocmd = vim.api.nvim_create_autocmd("BufDelete", {
    buffer = buf,
    group = "jupytext-nvim",
    once = true,
    callback = function()
      M.stop(buf)
    end,
  })
  refresh(state)
end

function M.stop(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local state = previews[buf]
  if not state then
    return false
  end
  previews[buf] = nil
  state.stopped = true
  for client in pairs(state.clients) do
    close(client)
  end
  if state.server then
    close(state.server)
  end
  if state.autocmd then
    pcall(vim.api.nvim_del_autocmd, state.autocmd)
  end
  return true
end

function M.toggle(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if M.stop(buf) then
    notify "Preview stopped"
  else
    M.start(buf)
  end
end

function M.setup()
  vim.api.nvim_create_autocmd("User", {
    pattern = "JupytextWritePost",
    group = "jupytext-nvim",
    callback = function(ev)
      local state = previews[ev.data.buf]
      if state then
        refresh(state)
      end
    end,
  })

  vim.api.nvim_create_user_command("JupytextPreview", function()
    M.toggle()
  end, {
    desc = "Toggle the notebook's HTML preview in the browser, reloading on write",
  })
end

return M
