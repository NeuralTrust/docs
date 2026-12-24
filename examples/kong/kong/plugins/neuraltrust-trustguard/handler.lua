-- NeuralTrust TrustGuard plugin for Kong Gateway (OSS and Enterprise 3.x).
--
-- Request path (access phase): the request body is sent to POST /v1/evaluate with
-- direction "input" before the upstream (model provider or MCP server) is called.
-- Response path (response phase, buffered proxying): the completion or the MCP result is
-- sent with direction "output" before the client receives it.
--
-- /v1/evaluate answers HTTP 200 for every evaluation, including "block": the decision is
-- always read from the "status" field, never from the HTTP status.
--
-- Single file on purpose: no custom requires, so it can run as a Konnect / streamed
-- custom plugin as well as a classic one.
local cjson = require("cjson.safe").new()
-- Keep empty arrays as arrays ("tools": []), avoid "\/" escapes and keep 16 significant
-- digits when a (masked) body has to be re-encoded.
cjson.decode_array_with_array_mt(true)
cjson.encode_escape_forward_slash(false)
cjson.encode_number_precision(16)
local http = require("resty.http")

local ngx = ngx
local kong = kong
local fmt = string.format

local Plugin = {
  PRIORITY = 790,   -- after auth plugins (jwt 1450, key-auth 1250, openid-connect 1050),
                    -- rate limiting (910), before ai-proxy (770)
  VERSION = "1.0.0",
}

local LLM_ROOTS = { "input", "messages", "system", "contents", "systemInstruction", "tools" }
local KNOWN = { allow = true, report = true, transform = true, ask = true, block = true, skip = true }

---------------------------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------------------------
local function is_object(v)
  if type(v) ~= "table" then return false end
  if next(v) == nil then return getmetatable(v) ~= cjson.array_mt end
  return v[1] == nil
end

local function is_array(v)
  return type(v) == "table" and (v[1] ~= nil or getmetatable(v) == cjson.array_mt)
end

local function header(name)
  if not name or name == "" then return nil end
  local v = kong.request.get_header(name)
  if type(v) == "table" then v = v[1] end
  if v == "" then return nil end
  return v
end

local function text_of(c)
  if type(c) == "string" then return c end
  if is_array(c) then
    local out = {}
    for _, p in ipairs(c) do
      if type(p) == "table" and type(p.text) == "string" then out[#out + 1] = p.text end
    end
    return table.concat(out, "\n")
  end
  return ""
end

local function has_llm_root(b)
  for _, k in ipairs(LLM_ROOTS) do
    if b[k] ~= nil and b[k] ~= cjson.null then return true end
  end
  return false
end

local function last_user_text(b)
  if type(b.input) == "string" then return b.input end
  local list = b.messages or b.contents or (is_array(b.input) and b.input) or nil
  if not is_array(list) then return "" end
  for i = #list, 1, -1 do
    local m = list[i]
    if type(m) == "table" and m.role == "user" then
      if is_array(m.parts) then return text_of(m.parts) end
      return text_of(m.content)
    end
  end
  return ""
end

-- Assistant text and tool calls of a provider response (OpenAI Chat / Responses,
-- Anthropic Messages, Gemini, Cohere v2). texts[] keeps {holder, key} so a masked value
-- can be written back; refs[] is parallel to calls[] and keeps {holder, key, obj} where the
-- tool-call arguments live (obj: stored as an object, not as a JSON string).
local function extract_completion(r)
  local texts, calls, refs = {}, {}, {}
  if is_array(r.choices) then
    for _, ch in ipairs(r.choices) do
      local m = type(ch) == "table" and ch.message
      if type(m) == "table" then
        if type(m.content) == "string" and m.content ~= "" then texts[#texts + 1] = { holder = m, key = "content" } end
        if type(m.refusal) == "string" and m.refusal ~= "" then texts[#texts + 1] = { holder = m, key = "refusal" } end
        if is_array(m.tool_calls) then
          for _, tc in ipairs(m.tool_calls) do
            calls[#calls + 1] = tc
            refs[#refs + 1] = { holder = type(tc) == "table" and tc["function"] or nil, key = "arguments", obj = false }
          end
        end
      end
    end
  elseif is_array(r.output) then
    for i, o in ipairs(r.output) do
      if type(o) == "table" and o.type == "message" and is_array(o.content) then
        for _, p in ipairs(o.content) do
          if type(p) == "table" and p.type == "output_text" and type(p.text) == "string" then
            texts[#texts + 1] = { holder = p, key = "text" }
          end
        end
      elseif type(o) == "table" and o.type == "function_call" then
        calls[#calls + 1] = { id = o.call_id or o.id or ("call_" .. i), type = "function",
          ["function"] = { name = o.name, arguments = type(o.arguments) == "string" and o.arguments or cjson.encode(o.arguments or {}) } }
        -- No arguments field: there is nothing to write back, so the ref is skipped.
        refs[#refs + 1] = { holder = o, key = "arguments", obj = type(o.arguments) ~= "string", skip = o.arguments == nil }
      end
    end
  elseif is_array(r.content) and r.type == "message" then
    for _, p in ipairs(r.content) do
      if type(p) == "table" and p.type == "text" and type(p.text) == "string" then texts[#texts + 1] = { holder = p, key = "text" } end
      if type(p) == "table" and p.type == "tool_use" then
        calls[#calls + 1] = { id = p.id, type = "function", ["function"] = { name = p.name, arguments = cjson.encode(p.input or {}) } }
        refs[#refs + 1] = { holder = p, key = "input", obj = true }
      end
    end
  elseif is_array(r.candidates) then
    for i, c in ipairs(r.candidates) do
      local parts = type(c) == "table" and type(c.content) == "table" and c.content.parts
      if is_array(parts) then
        for j, p in ipairs(parts) do
          if type(p) == "table" and type(p.text) == "string" and p.thought ~= true then texts[#texts + 1] = { holder = p, key = "text" } end
          if type(p) == "table" and type(p.functionCall) == "table" then
            calls[#calls + 1] = { id = fmt("call_%d_%d", i, j), type = "function",
              ["function"] = { name = p.functionCall.name, arguments = cjson.encode(p.functionCall.args or {}) } }
            refs[#refs + 1] = { holder = p.functionCall, key = "args", obj = true }
          end
        end
      end
    end
  elseif type(r.message) == "table" and is_array(r.message.content) then
    for _, p in ipairs(r.message.content) do
      if type(p) == "table" and p.type == "text" and type(p.text) == "string" then texts[#texts + 1] = { holder = p, key = "text" } end
    end
  end
  return texts, calls, refs
end

-- Write the masked assistant message of an output evaluation back into the provider
-- response `body`. We sent {messages = {{role = "assistant", content, tool_calls?}}}, so
-- transformed_payload carries the masked text and the masked tool-call arguments. Returns
-- the new body, or nil when anything does not line up (different tool-call count,
-- unparseable arguments, a missing message, several text parts changed): the caller then
-- applies transform_fallback and, by default, blocks.
local function apply_masked_completion(tp, body, texts, calls, refs)
  local msg = is_object(tp) and is_array(tp.messages) and tp.messages[1]
  if type(msg) ~= "table" or type(msg.content) ~= "string" then return nil end
  local tcs = is_array(msg.tool_calls) and msg.tool_calls or {}
  if #tcs ~= #calls then return nil end
  local args = {}
  for i, tc in ipairs(tcs) do
    local now = type(tc) == "table" and type(tc["function"]) == "table" and tc["function"].arguments
    if type(now) ~= "string" then return nil end
    local ref = refs[i]
    if not (ref and type(ref.holder) == "table") then return nil end
    if ref.skip then
      args[i] = false
    elseif ref.obj then
      local parsed = cjson.decode(now)
      if not is_object(parsed) then return nil end
      args[i] = parsed
    else
      args[i] = now
    end
  end
  local parts = {}
  for _, t in ipairs(texts) do parts[#parts + 1] = t.holder[t.key] end
  if msg.content ~= table.concat(parts, "\n") then
    if #texts ~= 1 then return nil end
    texts[1].holder[texts[1].key] = msg.content
  end
  for i = 1, #tcs do
    if args[i] ~= false then refs[i].holder[refs[i].key] = args[i] end
  end
  return cjson.encode(body)
end

-- Server-sent events: returns the list of decoded "data:" JSON objects.
local function sse_events(body)
  local events = {}
  for line in (body .. "\n"):gmatch("([^\n]*)\n") do
    local data = line:match("^data:%s?(.*)$")
    if data then
      data = data:gsub("\r$", "")
      if data ~= "" and data ~= "[DONE]" then
        local obj = cjson.decode(data)
        if type(obj) == "table" then events[#events + 1] = obj end
      end
    end
  end
  return events
end

local ANTHROPIC_EVENTS = { message_start = true, content_block_start = true, content_block_delta = true,
  content_block_stop = true, message_delta = true, message_stop = true, ping = true, error = true }

-- Reassemble an LLM completion from SSE chunks (OpenAI Chat, OpenAI Responses, Anthropic
-- Messages, Gemini): assistant text plus tool calls in the OpenAI shape. Tool-call arguments
-- arrive in pieces and are accumulated per call (choice tool index, Anthropic content block
-- index, Responses output index). Responses `.done` text is read only for a part that got no
-- deltas. `known` says whether any event had a provider shape we recognise, so an empty but
-- valid completion is told apart from a stream we cannot read.

local function sse_completion(events)
  local text, calls, acc_by, known, delta_seen = {}, {}, {}, false, {}
  local function acc_for(key, id, name)
    local acc = acc_by[key]
    if not acc then
      acc = { id = id, type = "function", ["function"] = { name = name or "", arguments = "" } }
      acc_by[key] = acc
      calls[#calls + 1] = acc
    end
    return acc
  end
  for _, e in ipairs(events) do
    if is_array(e.choices) or is_array(e.candidates) or (type(e.type) == "string"
        and (e.type:sub(1, 9) == "response." or ANTHROPIC_EVENTS[e.type])) then
      known = true
    end
    if is_array(e.choices) then
      for _, ch in ipairs(e.choices) do
        local d = type(ch) == "table" and ch.delta
        if type(d) == "table" then
          if type(d.content) == "string" then text[#text + 1] = d.content end
          if type(d.refusal) == "string" then text[#text + 1] = d.refusal end
          if is_array(d.tool_calls) then
            for _, tc in ipairs(d.tool_calls) do
              if type(tc) == "table" then
                local acc = acc_for("chat:" .. tostring(ch.index or 0) .. ":" .. tostring(tc.index or 0), tc.id)
                local f = type(tc["function"]) == "table" and tc["function"] or {}
                if type(f.name) == "string" then acc["function"].name = acc["function"].name .. f.name end
                if type(f.arguments) == "string" then acc["function"].arguments = acc["function"].arguments .. f.arguments end
              end
            end
          end
        end
      end
    elseif (e.type == "response.output_text.delta" or e.type == "response.refusal.delta") and type(e.delta) == "string" then
      if e.delta ~= "" then delta_seen[tostring(e.output_index) .. ":" .. tostring(e.content_index)] = true end
      text[#text + 1] = e.delta
    elseif e.type == "response.output_text.done" or e.type == "response.refusal.done" then
      local full = e.type == "response.output_text.done" and e.text or e.refusal
      if type(full) == "string" and not delta_seen[tostring(e.output_index) .. ":" .. tostring(e.content_index)] then
        text[#text + 1] = full
      end
    elseif e.type == "response.output_item.added" and type(e.item) == "table" and e.item.type == "function_call" then
      local acc = acc_for("resp:" .. tostring(e.output_index or e.item.id), e.item.call_id or e.item.id, e.item.name)
      if type(e.item.arguments) == "string" then acc["function"].arguments = e.item.arguments end
    elseif e.type == "response.function_call_arguments.delta" and type(e.delta) == "string" then
      local acc = acc_for("resp:" .. tostring(e.output_index or e.item_id), e.item_id)
      acc["function"].arguments = acc["function"].arguments .. e.delta
    elseif e.type == "response.function_call_arguments.done" and type(e.arguments) == "string" then
      -- The full arguments repeat what the deltas carried: only fill a call that got none.
      local acc = acc_for("resp:" .. tostring(e.output_index or e.item_id), e.item_id)
      if acc["function"].arguments == "" then acc["function"].arguments = e.arguments end
    elseif e.type == "content_block_start" and type(e.content_block) == "table" and e.content_block.type == "text" then
      if type(e.content_block.text) == "string" then text[#text + 1] = e.content_block.text end
    elseif e.type == "content_block_start" and type(e.content_block) == "table" and e.content_block.type == "tool_use" then
      acc_for("anth:" .. tostring(e.index or 0), e.content_block.id, e.content_block.name)
    elseif e.type == "content_block_delta" and type(e.delta) == "table" then
      if type(e.delta.text) == "string" then
        text[#text + 1] = e.delta.text
      elseif e.delta.type == "input_json_delta" and type(e.delta.partial_json) == "string" then
        local acc = acc_for("anth:" .. tostring(e.index or 0))
        acc["function"].arguments = acc["function"].arguments .. e.delta.partial_json
      end
    elseif is_array(e.candidates) then
      local texts, gcalls = extract_completion(e)
      for _, s in ipairs(texts) do text[#text + 1] = s.holder[s.key] end
      for _, c in ipairs(gcalls) do
        c.id = "call_" .. (#calls + 1)
        calls[#calls + 1] = c
      end
    end
  end
  return table.concat(text), calls, known
end

local function first_jsonrpc(events)
  for _, e in ipairs(events) do
    if e.jsonrpc == "2.0" then return e end
  end
end

local function jwt_claims()
  local tok = kong.ctx.shared.authenticated_jwt_token
  if type(tok) ~= "string" then return nil end
  local seg = tok:match("^[^.]+%.([^.]+)%.")
  if not seg then return nil end
  seg = seg:gsub("-", "+"):gsub("_", "/")
  local pad = #seg % 4
  if pad > 0 then seg = seg .. string.rep("=", 4 - pad) end
  local raw = ngx.decode_base64(seg)
  return raw and cjson.decode(raw) or nil
end

local function consumer_id(conf)
  if conf.consumer_id_source == "none" then return nil end
  if conf.consumer_id_source == "header" then return header(conf.consumer_id_header) end
  local c = kong.client.get_consumer()
  if c then return c.username or c.custom_id or c.id end
  local cred = kong.client.get_credential()
  if cred then return cred.consumer_id or cred.id end
  return nil
end

local function user_attrs(conf)
  local uid, email = header(conf.user_id_header), header(conf.user_email_header)
  if not uid or not email then
    local claims = jwt_claims()
    if type(claims) == "table" then
      uid = uid or (conf.user_id_claim and claims[conf.user_id_claim])
      email = email or (conf.user_email_claim and claims[conf.user_email_claim])
    end
  end
  if uid == nil and email == nil then return nil end
  local u = {}
  if uid ~= nil then u.id = tostring(uid) end
  if email ~= nil then u.email = tostring(email) end
  return u
end

-- Verdict headers for the client (expose_headers). kong.response.set_header works in both
-- the access and the response phase; a plugin with a response handler cannot also have a
-- header_filter.
local function set_out_header(name, value)
  local t = kong.ctx.plugin.out_headers or {}
  t[name] = value
  kong.ctx.plugin.out_headers = t
  if kong.ctx.plugin.expose and value ~= nil then
    kong.response.set_header(name, tostring(value))
  end
end

local function deny(conf, status, message, extra_headers, trace_id, kind)
  local headers = { ["Content-Type"] = "application/json" }
  for k, v in pairs(extra_headers or {}) do headers[k] = v end
  if conf.expose_headers then
    for k, v in pairs(kong.ctx.plugin.out_headers or {}) do headers[k] = v end
  end
  local ctx = kong.ctx.plugin
  if ctx.protocol == "mcp" and ctx.rpc_id ~= nil and kind == "trustguard_block" then
    -- MCP clients expect a JSON-RPC error for the same id. Official MCP SDKs abort the whole
    -- session on a non-2xx answer, so the HTTP status is mcp_block_status (default 200).
    return kong.response.exit(conf.mcp_block_status, cjson.encode({ jsonrpc = "2.0", id = ctx.rpc_id, error = {
      code = -32001, message = message, data = { type = kind, trace_id = trace_id } } }), headers)
  end
  -- OpenAI-style error so SDK clients surface the message.
  return kong.response.exit(status, cjson.encode({ error = {
    message = message, type = kind, code = kind, trace_id = trace_id } }), headers)
end

-- fail_mode. Returns true when the caller must stop (response already sent).
local function failure(conf, direction, reason, retry_after)
  kong.log.warn("TrustGuard ", direction, " evaluation failed: ", reason)
  set_out_header("X-TrustGuard-Failure", reason)
  kong.ctx.plugin[direction .. "_failure"] = reason
  if conf.fail_mode == "open" then
    return false
  end
  deny(conf, 503, "TrustGuard unavailable", { ["Retry-After"] = tostring(retry_after or 5) }, nil, "trustguard_unavailable")
  return true
end

-- The fourth result says the failure may come from a file URL: a rejected attachment or a timeout.
local function evaluate(conf, req)
  local body = cjson.encode(req)
  local httpc = http.new()
  httpc:set_timeout(conf.timeout)
  local url = conf.trustguard_url:gsub("/+$", "")
  if url:sub(-12) ~= "/v1/evaluate" then url = url .. "/v1/evaluate" end
  local res, err = httpc:request_uri(url, {
    method = "POST",
    body = body,
    ssl_verify = conf.ssl_verify,
    headers = {
      ["Content-Type"] = "application/json",
      ["Authorization"] = "Bearer " .. conf.api_key,
      ["User-Agent"] = "kong-neuraltrust-trustguard/" .. Plugin.VERSION,
    },
  })
  if not res then return nil, "callout_failed: " .. tostring(err), nil, err == "timeout" end
  if res.status == 429 then
    local r = cjson.decode(res.body or "")
    local reason = "rate_limited" .. ((type(r) == "table" and type(r.reason) == "string") and ("_" .. r.reason) or "")
    return nil, reason, tonumber(res.headers["Retry-After"])
  end
  if res.status < 200 or res.status > 299 then
    local r = cjson.decode(res.body or "")
    local maybe_file = res.status == 400 and type(r) == "table" and type(r.error) == "string"
      and r.error:find("invalid attachment", 1, true) ~= nil
    return nil, "http_" .. res.status, nil, maybe_file
  end
  local r = cjson.decode(res.body or "")
  if not is_object(r) or type(r.status) ~= "string" then return nil, "bad_response" end
  if not KNOWN[r.status] then return nil, "unknown_status_" .. r.status end
  return r
end

local function build_request(conf, direction, protocol, payload, model)
  local ctx = kong.ctx.plugin
  local req = { protocol = protocol, direction = direction, payload = payload }
  if not ctx.identity then
    local route = kong.router.get_route()
    local service = kong.router.get_service()
    ctx.identity = {
      session_id = header(conf.session_id_header),
      consumer_id = consumer_id(conf),
      user = user_attrs(conf),
      application = (route and route.name) or (service and service.name) or "kong",
    }
  end
  local id = ctx.identity
  req.session_id = id.session_id
  req.consumer_id = id.consumer_id
  local attrs = { source = { application = id.application } }
  if id.user then attrs.user = id.user end
  if type(model) == "string" and model ~= "" then
    attrs.model = { name = model, provider = conf.model_provider }
  end
  req.attributes = attrs
  return req
end

local function record(direction, r)
  set_out_header("X-TrustGuard-" .. (direction == "input" and "Input" or "Output") .. "-Status", r.status)
  if r.trace_id then
    set_out_header("X-TrustGuard-" .. (direction == "input" and "Input" or "Output") .. "-Trace-Id", r.trace_id)
  end
  kong.log.set_serialize_value("trustguard." .. direction .. ".status", r.status)
  kong.log.set_serialize_value("trustguard." .. direction .. ".trace_id", r.trace_id)
end

-- Turns transform/ask into a final action: "allow" | "block" | "mask".
local function decide(conf, direction, r)
  if r.status == "block" then return "block" end
  if r.status == "ask" then return conf.ask_policy == "block" and "block" or "allow" end
  if r.status == "transform" then
    local want = (direction == "input") and conf.mask_request or conf.mask_response
    if want then return "mask" end
    return conf.transform_fallback == "block" and "block" or "allow"
  end
  return "allow" -- allow, report, skip
end

---------------------------------------------------------------------------------------------
-- files in the request
---------------------------------------------------------------------------------------------
-- TrustGuard reads files from payload.attachments, while providers carry them inside the
-- user message. take_files moves the bytes of each inline file into an attachment (moved,
-- not copied, so the evaluated body does not double in size) and lists each URL as an
-- attachment that TrustGuard fetches. put_files_back undoes the move on a masked body.
local NOT_USER = { assistant = true, model = true, tool = true, system = true, developer = true }

local function str(v)
  return type(v) == "string" and v ~= "" and v or nil
end

-- Standard padded base64, the only form TrustGuard decodes, or nil.
local function standard_base64(v)
  if v:find("[%s_-]") then v = v:gsub("%s+", ""):gsub("-", "+"):gsub("_", "/") end
  v = v:match("^([%w+/]+)=*$")
  if not v or #v % 4 == 1 then return nil end
  return v .. ("="):rep(-#v % 4)
end

-- One provider value (data URL, http(s) URL, or bare base64) as an attachment, or nil when
-- TrustGuard could not read it: a provider file id, gs://, a Gemini Files URI (it needs the
-- caller's key), or bad base64. One such entry would make TrustGuard reject the whole call.
local function as_attachment(value, name, ctype)
  local scheme = (value:match("^%s*(%a[%w+.-]*):") or ""):lower()
  if scheme == "http" or scheme == "https" then
    if value:lower():find("^%s*https?://generativelanguage%.googleapis%.com[:/].*/files/") then return nil end
    return { filename = name, content_type = ctype, url = value }
  end
  if scheme == "data" then
    local comma = value:find(",", 1, true)
    local meta = comma and value:sub(1, comma - 1)
    if not meta or not meta:lower():find(";%s*base64%s*$") then return nil end
    ctype = str(meta:match("^%s*%a+:([^;]*)")) or ctype
    value = value:sub(comma + 1)
  elseif scheme ~= "" then
    return nil
  end
  local data = standard_base64(value)
  return data and { filename = name, content_type = ctype, data = data }
end

local function take_files(body)
  local own = body.attachments
  if own == cjson.null then own = nil end
  local files = { own = own, list = {}, moved = {}, unchecked = 0, urls = 0 }
  if own ~= nil and not is_array(own) then return files end

  local function at(path, ...)
    local out = {}
    for i, k in ipairs(path) do out[i] = k end
    for _, k in ipairs({ ... }) do out[#out + 1] = k end
    return out
  end

  local function add(holder, path, key, name, ctype)
    local value = str(holder[key])
    if not value then return end
    local a = as_attachment(value, name, ctype)
    if not a then
      files.unchecked = files.unchecked + 1
      return
    end
    files.list[#files.list + 1] = a
    if a.url then
      files.urls = files.urls + 1
    else
      files.moved[#files.moved + 1] = { path = path, key = key, value = value }
      holder[key] = ""
    end
  end

  local parts
  local function part(p, path)
    local kind = (str(p.type) or ""):lower()
    if kind == "image_url" or kind == "input_image" then
      if is_object(p.image_url) then
        add(p.image_url, at(path, "image_url"), "url", "image", "image/*")
      else
        add(p, path, "image_url", "image", "image/*")
      end
      if str(p.file_id) then files.unchecked = files.unchecked + 1 end
    elseif (kind == "image" or kind == "document") and is_object(p.source) then
      local src, src_path = p.source, at(path, "source")
      local name = str(p.title) or (kind == "image" and "image" or "file")
      local ctype = str(src.media_type) or (kind == "image" and "image/*" or "application/octet-stream")
      -- A "text" source is plain text that TrustGuard already reads in the message.
      if src.type ~= "text" then add(src, src_path, "data", name, ctype) end
      add(src, src_path, "url", name, ctype)
      if str(src.file_id) then files.unchecked = files.unchecked + 1 end
      parts(src.content, at(src_path, "content"))
    elseif kind == "file" or kind == "input_file" then
      local f, f_path = p, path
      if is_object(p.file) then f, f_path = p.file, at(path, "file") end
      local name = str(f.filename) or "file"
      add(f, f_path, "file_data", name, "application/octet-stream")
      add(f, f_path, "file_url", name, "application/octet-stream")
      if str(f.file_id) then files.unchecked = files.unchecked + 1 end
    end
    -- Gemini parts have no type, and its API takes both spellings.
    for _, k in ipairs({ "inlineData", "inline_data" }) do
      local d = p[k]
      if is_object(d) then add(d, at(path, k), "data", "file", str(d.mimeType) or str(d.mime_type) or "application/octet-stream") end
    end
    for _, k in ipairs({ "fileData", "file_data" }) do
      local d = p[k]
      if is_object(d) then
        local ctype = str(d.mimeType) or str(d.mime_type) or "application/octet-stream"
        add(d, at(path, k), "fileUri", "file", ctype)
        add(d, at(path, k), "file_uri", "file", ctype)
      end
    end
  end

  parts = function(c, path)
    if is_object(c) then return part(c, path) end
    if not is_array(c) then return end
    for i, p in ipairs(c) do
      if is_object(p) then part(p, at(path, i)) end
    end
  end

  local function turn(m, path)
    if not is_object(m) or NOT_USER[(str(m.role) or ""):lower()] then return end
    parts(m.content, at(path, "content"))
    parts(m.parts, at(path, "parts"))
    part(m, path)
  end

  for _, root in ipairs({ "messages", "input", "contents" }) do
    local v = body[root]
    if is_array(v) then
      for i, m in ipairs(v) do turn(m, { root, i }) end
    else
      turn(v, { root })
    end
  end
  return files
end

-- Sets body.attachments to the caller's own entries plus the files found.
local function attach_files(body, files, with_urls)
  if #files.list == 0 then return end
  local out = setmetatable({}, cjson.array_mt)
  for _, a in ipairs(files.own or {}) do out[#out + 1] = a end
  for _, a in ipairs(files.list) do
    if with_urls or not a.url then out[#out + 1] = a end
  end
  body.attachments = #out > 0 and out or nil
  -- TrustGuard takes attachments only beside "input" or "messages"; Gemini has "contents".
  if body.input == nil and body.messages == nil then
    body.messages = setmetatable({}, cjson.array_mt)
    files.added_messages = true
  end
end

-- Returns false when the masked body no longer has a file's place.
local function put_files_back(tp, files)
  for _, f in ipairs(files.moved) do
    local node = tp
    for _, k in ipairs(f.path) do
      node = type(node) == "table" and node[k] or nil
    end
    if type(node) ~= "table" or node[f.key] ~= "" then return false end
    node[f.key] = f.value
  end
  if #files.list > 0 then tp.attachments = files.own end
  if files.added_messages then tp.messages = nil end
  return true
end

---------------------------------------------------------------------------------------------
-- request path
---------------------------------------------------------------------------------------------
local function no_output(reason)
  -- Nothing to evaluate on the way back: proxy unbuffered (keeps streaming working).
  -- Kong turns buffered proxying on for every route that has a plugin with a response
  -- handler; this per-request opt-out is what lets stream:true requests stream.
  kong.ctx.plugin.output_skip = reason
  ngx.ctx.buffered_proxying = nil
end

function Plugin:access(conf)
  local ctx = kong.ctx.plugin
  ctx.expose = conf.expose_headers
  if conf.evaluate_output then
    -- Ask the upstream for an uncompressed body so it can be read in the response phase.
    kong.service.request.clear_header("Accept-Encoding")
  end

  local method = kong.request.get_method()
  if method ~= "POST" and method ~= "PUT" and method ~= "PATCH" then
    -- e.g. MCP GET (SSE notification stream) or DELETE (session end): nothing to evaluate.
    return no_output("no_body_method")
  end

  local raw, err = kong.request.get_raw_body(conf.max_body_bytes)
  if not raw then
    -- Body larger than max_body_bytes (or unreadable): never forward it uninspected in closed mode.
    if failure(conf, "input", "oversize_or_unreadable: " .. tostring(err)) then return end
    return no_output("input_failure")
  end
  if raw == "" then return no_output("empty_body") end
  if #raw > conf.max_body_bytes then
    if failure(conf, "input", "oversize") then return end
    return no_output("input_failure")
  end

  local ctype = (kong.request.get_header("Content-Type") or ""):lower()
  if ctype ~= "" and not ctype:find("json", 1, true) then return no_output("not_json") end

  local body = cjson.decode(raw)
  if is_array(body) and type(body[1]) == "table" and body[1].jsonrpc == "2.0" then
    -- JSON-RPC batch: /v1/evaluate takes one message. Treat as a failure so it is never
    -- forwarded uninspected in closed mode.
    if failure(conf, "input", "jsonrpc_batch_unsupported") then return end
    return no_output("input_failure")
  end
  if not is_object(body) then return no_output("not_json_object") end

  local protocol = conf.protocol
  if protocol == "auto" then protocol = (body.jsonrpc == "2.0") and "mcp" or "llm" end
  ctx.protocol = protocol
  ctx.model = type(body.model) == "string" and body.model or nil

  local payload
  if protocol == "mcp" then
    if body.jsonrpc ~= "2.0" then return no_output("not_jsonrpc") end
    if body.method == nil then return no_output("jsonrpc_no_method") end
    ctx.rpc_id = body.id
    if body.id == nil then
      -- Notification (e.g. notifications/initialized): no response body to evaluate.
      ctx.output_skip = "jsonrpc_notification"
    end
    payload = body
  else
    if not has_llm_root(body) then return no_output("not_llm_body") end
    if body.stream == true then
      ctx.streaming = true
      if conf.stream_policy == "reject" then
        return deny(conf, 400, "Streaming is not allowed on this route", nil, nil, "trustguard_stream_rejected")
      end
    end
    payload = (conf.payload_mode == "minimal") and { input = last_user_text(body) } or body
  end

  if conf.evaluate_input then
    local files = payload == body and protocol == "llm" and take_files(body) or nil
    if files then attach_files(body, files, true) end
    local r, ferr, retry, maybe_file = evaluate(conf, build_request(conf, "input", protocol, payload, ctx.model))
    if maybe_file and files and files.urls > 0 then
      -- A URL that TrustGuard cannot fetch, or fetches too slowly, must not fail a request
      -- the provider could serve: evaluate the rest without the URLs.
      files.unchecked = files.unchecked + files.urls
      attach_files(body, files, false)
      r, ferr, retry = evaluate(conf, build_request(conf, "input", protocol, payload, ctx.model))
    end
    if files and files.unchecked > 0 then
      kong.log.warn("TrustGuard did not check ", files.unchecked, " file(s) of the request")
      kong.log.set_serialize_value("trustguard.input.files_unchecked", files.unchecked)
      set_out_header("X-TrustGuard-Files-Unchecked", files.unchecked)
    end
    if not r then
      if failure(conf, "input", ferr, retry) then return end
    else
      record("input", r)
      local action = decide(conf, "input", r)
      if action == "block" then
        return deny(conf, conf.block_status, conf.block_message, nil, r.trace_id, "trustguard_block")
      elseif action == "mask" then
        local tp = r.transformed_payload
        local ok = false
        if is_object(tp) then
          if protocol == "mcp" then
            ok = tp.jsonrpc == "2.0"
          else
            ok = conf.payload_mode == "full" and has_llm_root(tp) and put_files_back(tp, files)
          end
        end
        if ok then
          local new = cjson.encode(tp)
          kong.service.request.set_raw_body(new)
          set_out_header("X-TrustGuard-Input-Masked", "true")
        elseif conf.transform_fallback == "block" then
          return deny(conf, conf.block_status, conf.block_message, nil, r.trace_id, "trustguard_block")
        end
      end
    end
  end

  if not conf.evaluate_output then return no_output("output_disabled") end
  if ctx.output_skip then return no_output(ctx.output_skip) end
  if ctx.streaming and conf.stream_policy == "allow" then
    set_out_header("X-TrustGuard-Output-Status", "unevaluated_stream")
    return no_output("stream_unevaluated")
  end
end

---------------------------------------------------------------------------------------------
-- response path (only runs with buffered proxying)
---------------------------------------------------------------------------------------------
local function write_response(status, body, headers)
  local out = {}
  for k, v in pairs(headers or {}) do
    local lk = k:lower()
    if lk ~= "content-length" and lk ~= "transfer-encoding" and lk ~= "content-encoding" and lk ~= "connection" then
      out[k] = v
    end
  end
  for k, v in pairs(kong.ctx.plugin.out_headers or {}) do
    if kong.ctx.plugin.expose then out[k] = v end
  end
  return kong.response.exit(status, body, out)
end

function Plugin:response(conf)
  local ctx = kong.ctx.plugin
  if not conf.evaluate_output or ctx.output_skip then return end

  local status = kong.service.response.get_status()
  if not status or status < 200 or status > 299 then return end   -- provider errors pass through
  local headers = kong.service.response.get_headers() or {}
  local raw = kong.service.response.get_raw_body()
  if not raw or raw == "" then return end
  local enc = headers["Content-Encoding"] or headers["content-encoding"]
  if type(enc) == "table" then enc = enc[1] end
  if enc and enc:lower() == "gzip" then
    local inflated = require("kong.tools.gzip").inflate_gzip(raw)
    if not inflated then
      if failure(conf, "output", "gzip_decode_failed") then return end
      return
    end
    raw = inflated
  elseif enc and enc ~= "" and enc:lower() ~= "identity" then
    if failure(conf, "output", "unsupported_content_encoding_" .. enc) then return end
    return
  end
  if #raw > conf.max_body_bytes then
    if failure(conf, "output", "oversize") then return end
    return
  end

  local ctype = headers["Content-Type"] or headers["content-type"] or ""
  if type(ctype) == "table" then ctype = ctype[1] end
  ctype = ctype:lower()
  local is_sse = ctype:find("text/event-stream", 1, true) ~= nil
  local protocol = ctx.protocol or "llm"

  local payload, writer
  if is_sse then
    local events = sse_events(raw)
    if protocol == "mcp" then
      -- MCP streamable HTTP may answer a POST with an SSE stream carrying the JSON-RPC response.
      local msg = first_jsonrpc(events)
      if not msg or msg.result == nil then return end
      payload = msg
      writer = function(tp)
        if not (is_object(tp) and tp.jsonrpc == "2.0" and tp.result ~= nil) then return nil end
        return "event: message\ndata: " .. cjson.encode(tp) .. "\n\n"
      end
    else
      local text, calls, known = sse_completion(events)
      if text == "" and #calls == 0 then
        -- No provider shape we recognise: we cannot read the stream, so fail_mode decides.
        -- A recognised stream with no text and no tool call is an empty completion.
        if #events > 0 and not known and failure(conf, "output", "unparsed_stream") then return end
        return
      end
      local m = { role = "assistant", content = text }
      if #calls > 0 then m.tool_calls = calls end
      payload = { messages = { m } }
      writer = function() return nil end   -- a stream cannot be rewritten safely
    end
  else
    local body = cjson.decode(raw)
    if not is_object(body) then return end
    if protocol == "mcp" or body.jsonrpc == "2.0" then
      protocol = "mcp"
      if body.result == nil then return end    -- JSON-RPC error: nothing to evaluate
      payload = body
      writer = function(tp)
        if not (is_object(tp) and tp.jsonrpc == "2.0" and tp.result ~= nil) then return nil end
        return cjson.encode(tp)
      end
    else
      local texts, calls, refs = extract_completion(body)
      if #texts == 0 and #calls == 0 then return end
      local parts = {}
      for _, t in ipairs(texts) do parts[#parts + 1] = t.holder[t.key] end
      local m = { role = "assistant", content = table.concat(parts, "\n") }
      if #calls > 0 then m.tool_calls = calls end
      -- A raw provider response is rejected with 400; it must be sent as an assistant message.
      payload = { messages = { m } }
      writer = function(tp) return apply_masked_completion(tp, body, texts, calls, refs) end
    end
  end

  local r, ferr, retry = evaluate(conf, build_request(conf, "output", protocol, payload, ctx.model))
  if not r then
    if failure(conf, "output", ferr, retry) then return end
    return
  end
  record("output", r)
  local action = decide(conf, "output", r)
  if action == "block" then
    return deny(conf, conf.block_status, conf.block_message, nil, r.trace_id, "trustguard_block")
  elseif action == "mask" then
    local new = writer(r.transformed_payload)
    if new then
      set_out_header("X-TrustGuard-Output-Masked", "true")
      return write_response(status, new, headers)
    elseif conf.transform_fallback == "block" then
      return deny(conf, conf.block_status, conf.block_message, nil, r.trace_id, "trustguard_block")
    end
  end
  -- allowed: Kong sends the buffered upstream response unchanged.
end

return Plugin
