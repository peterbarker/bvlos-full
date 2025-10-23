--[[
   monitor silvus radio data to stream and log
--]]

local MAV_SEVERITY = {EMERGENCY=0, ALERT=1, CRITICAL=2, ERROR=3, WARNING=4, NOTICE=5, INFO=6, DEBUG=7}

PARAM_TABLE_KEY = 46
PARAM_TABLE_PREFIX = "SLV_"

local PORT_HEATBEAT = 8888
local MAX_GROUND_RADIOS = 8

-- add a parameter and bind it to a variable
function bind_add_param(name, idx, default_value)
    assert(param:add_param(PARAM_TABLE_KEY, idx, name, default_value), string.format('could not add param %s', name))
    return Parameter(PARAM_TABLE_PREFIX .. name)
end

-- Setup Parameters
assert(param:add_table(PARAM_TABLE_KEY, PARAM_TABLE_PREFIX, 63), 'could not add param table')

--[[
  // @Param: SLV_ENABLE
  // @DisplayName: enable Silvus monitor
  // @Description: Enable Silvus monitor
  // @Values: 0:Disabled,1:Enabled
  // @User: Standard
--]]
local SLV_ENABLE = bind_add_param('ENABLE',  1, 1)
if SLV_ENABLE:get() == 0 then
   return
end

local SLV_LOCAL_IP = { bind_add_param('LOCAL_IP0', 2, 192),
                 bind_add_param('LOCAL_IP1', 3, 168),
                 bind_add_param('LOCAL_IP2', 4, 0),
                 bind_add_param('LOCAL_IP3', 5, 2) }

--[[
  // @Param: SLV_RATE
  // @DisplayName: request rate
  // @Description: request rate
  // @Units: Hz
  // @User: Standard
--]]
local SLV_RATE = bind_add_param('REQ_RATE', 6, 1)

--[[
  // @Param: SLV_HTTP_PORT
  // @DisplayName: Silvus HTTP port
  // @Description: Silvus HTTP port
  // @Units: m
  // @User: Standard
--]]
local SLV_HTTP_PORT = bind_add_param('HTTP_PORT', 10, 80)

local SLV_LOCAL_NODEID = bind_add_param('LOCAL_NODEID', 14, 42)
local SLV_INFO = bind_add_param('INFO', 15, 2) -- 1 is important (and infrequent) errors, 2 is general errors, 3 is short flood, 4 is per-item flood
-- 16 was log rate
local SLV_NVF_RATE = bind_add_param('NVF_RATE', 17, -1) -- max rate to send nvf for any message at. -1 means no restriction
local SLV_REQ_TIMEOUT = bind_add_param('REQ_TIMEOUT', 18, 250) -- request timeout in milliseconds
local SLV_DEST_NODEID = bind_add_param('DEST_NODEID', 19, 43) -- destination node id for weakest_link
local SLV_REQ_CHU_TO = bind_add_param('REQ_CHU_TO', 20, 5000) -- timeout for chunked replies in milliseconds
local SLV_REQ_MAX = bind_add_param('REQ_MAX', 21, 5) -- max no requests to do at a time
local SLV_OPTIONS = bind_add_param('OPTIONS', 22, 0) -- 1 = print weak link and network status (max snr) updates, 2 = send network status separately, 4 = log info_msg less than 3 (regardless of whether they're being displayed), 8 = log all info_msg

local OPTION_SHOW_WL_AND_NS = (1<<0)
local OPTION_NS_SEP = (1<<1)
local OPTION_LOG_GCS_TEXT_LT3 = (1<<2)
local OPTION_LOG_GCS_TEXT = (1<<3)

gcs:send_text(MAV_SEVERITY.INFO, "Silvus: Starting")

local sock = nil
local http_reply = nil
local reply_start_time = nil
local json_req = ""
local num_json_req = 0
local REQUEST_TIMEOUT = 250
local last_request_ms = nil
local last_nvf_ms = nil
local last_flush_ms = nil
local REQUESTED_APIS_NODES = ""
local json = require("json")
-- NODEID_TABLE is populated with integers
local NODEID_TABLE = { tostring(math.floor(SLV_LOCAL_NODEID:get())), tostring(math.floor(SLV_DEST_NODEID:get())) }
local json_log = nil
local NODE_NAMES = require("nodes")
local http_request_table = {
   -- api          params   local/single remote
   -- { "streamscape_data",nil, true, false},
   { "network_status",     nil,         true, false },
   { "noise_level",        nil,         true, false },
   { "link_throughput",    { "RN", 1 }, true, true },
   { "nbr_rssi",           { "RN" },    false,true },
   { "nbr_mcs",            { "RN" },    true, true },
   { "weakest_link",       { "DN" },    true, false },
}

--[[
   get IP address of local radio
--]]
local function local_ip()
   return string.format("%u.%u.%u.%u", SLV_LOCAL_IP[1]:get(), SLV_LOCAL_IP[2]:get(), SLV_LOCAL_IP[3]:get(), SLV_LOCAL_IP[4]:get())
end

local function nows()
   return millis():tofloat() * 0.001
end

local function opt_set(OPT)
   return (SLV_OPTIONS:get() & OPT) ~= 0
end

--1 = emergency, 2 = warning, 3 = info
local function info_msg(inf, sev, msg)
   if SLV_INFO:get() >= inf then
      if sev == 1 then
         gcs:send_text(MAV_SEVERITY.EMERGENCY, "SilvusE: "..msg)
      elseif sev == 2 then
         gcs:send_text(MAV_SEVERITY.WARNING, "SilvusW: "..msg)
      else 
         gcs:send_text(MAV_SEVERITY.INFO, "SilvusI: "..msg)
      end
   end
   if ((opt_set(OPTION_LOG_GCS_TEXT_LT3) and inf <= 2) or opt_set(OPTION_LOG_GCS_TEXT)) and json_log then
      -- had to do the write call directly like this, because this function has to be before log_to_json().
      -- note that it needs log_to_json() to be called at some point to initialise the json_log variable (which is done right before the update loop starts).
      -- note that it logs them whether or not the INFO param is set to show them.
      json_log:write("GCSMSG("..inf.."-"..sev.."): "..msg.."\n")
   end
end

local function opt_msg(opt, msg)
   if opt_set(opt) then
      -- Using info_msg() to avoid duplicting the json_log code
      info_msg(0, 3, msg)
   end
end

local function update_json_log_name()
   -- set this global at the start of the function so we can be sure it will always be set after this function is called
   local json_log_name = "json.log"
   local foln = "jsonlogs/"
   local nln = io.open(foln.."nextlogno.txt",'r')
   if not nln then
      foln = "APM/jsonlogs/"
      nln = io.open(foln.."/nextlogno.txt",'r')
   end
   if not nln then
      info_msg(1, 3, "Couldn't open jsonlogs/nextlogno.txt or APM/jsonlogs/jsonlogno.txt. Using "..json_log_name.." as logname")
      return json_log_name
   end
   local nln_contents = nln:read("*a")
   local logno = tonumber(nln_contents)
   nln:close()

   nln = io.open(foln.."nextlogno.txt",'w')
   if not nln or not logno then
      info_msg(1, 3, "Couldn't write to "..foln.."scripts/nextlogno.txt or it didn't have number. Using "..json_log_name.." as logname")
      return json_log_name
   end
   nln:write(logno+1)
   nln:close()
   json_log_name = foln.."json"..logno..".log"
   info_msg(1, 3, "Using "..json_log_name.." as logname")
   return json_log_name
end

local function log_to_json(data)
   if not json_log then
      local json_log_name = update_json_log_name()
      json_log = io.open(json_log_name,'wb')
   end
   if not json_log then
      info_msg(1, 2, "Json log's file open failed")
      return
   end
   json_log:write(data.."\n")
end

-- just checks whether nid is in the table, returns true if it is, false if not
local function checknidintable(nid)
   for i = 1, #NODEID_TABLE do
      if NODEID_TABLE[i] == nid then
         return true
      end
   end
   return false
end

local function nidname(nid)
   -- returns Node name or otherwise just the number itself
   -- make sure not to call it on nids that haven't been added to table, other than in checkaddnidintable()
   -- else it will send the not expected message each time.
   if type(nid) ~= "string" then
      log_to_json("Fail: nidname: nid "..nid.." is "..type(nid).." not string")
   end
   local nam = NODE_NAMES[nid]
   if nam == nil then
      nam = nid
      -- don't add to nidtable here
      if not checknidintable(nid) then
         -- only send message the first time
         info_msg(2, 2, "Node ID "..nid.." was not expected.")
      end
   end
   return nam
end

-- returns true if nid already in NODEID_TABLE, else it also adds nid to the table and returns false.
local function checkaddnidintable(nid)
   if checknidintable(nid) then
      return true
   end
   info_msg(2, 3, "Seen new node: "..nid.."("..nidname(nid)..")")
   -- add new item
   if type(nid) ~= "string" then
      log_to_json("Fail: checkaddnidintable: nid "..nid.." is "..type(nid).."not string")
   end
   table.insert(NODEID_TABLE, tostring(nid))
   return false
end

local function send_nvf(nodeid, nvfidloc, nvfidrem, res)
   local now = millis()
   if SLV_NVF_RATE:get() > 0 then
      local nvf_period_ms = 1000.0/SLV_NVF_RATE:get()
      if (last_nvf_ms ~= nil) and ((now - last_nvf_ms) < nvf_period_ms) then
         if tonumber(nodeid) == SLV_LOCAL_NODEID:get() then
            info_msg(3, 2, "NVF: Too soon, not sending "..nvfidloc)
         else
            info_msg(3, 2, "NVF: Too soon, not sending "..nvfidrem)
         end
         return
      end
   end
   last_nvf_ms = now

   if type(res) ~= "table" then
      if tonumber(nodeid) == SLV_LOCAL_NODEID:get() then
         gcs:send_named_float(nvfidloc, res)
      else
         gcs:send_named_float(nvfidrem, res)
      end
   else
      for i = 1, #res do
         if tonumber(nodeid) == SLV_LOCAL_NODEID:get() and res[i] ~= nil then
            gcs:send_named_float(nvfidloc..i, res[i])
         elseif res[i] ~= nil then
            gcs:send_named_float(nvfidrem..i, res[i])
         else
            log_to_json("Fail: send_nvf: res[i] is nil.")
         end 
      end
   end
end

local function send_nvf_single(nvfid, res)
   send_nvf(SLV_LOCAL_NODEID:get(), nvfid, "SR_x", res)
end

local function save_to_json_rep(data)
   local json_rep = io.open("json_rep.txt",'wb')
   if not json_rep then
      info_msg(1, 2, "save_to_json_rep's file open failed")
      return
   end
   json_rep:write(data)
   json_rep:close()
end

-- Turn a table into a string.
-- From https://stackoverflow.com/questions/6075262/lua-table-tostringtablename-and-table-fromstringstringtable-functions
function serialise_table(val, name, skipnewlines, depth)
   skipnewlines = skipnewlines or false
   depth = depth or 0

   local ret = string.rep(" ", depth)

   if name then ret = ret .. name .. ": " end

   if type(val) == "table" then
      ret = ret .. "{" .. (not skipnewlines and "\n" or "")
      for k, v in pairs(val) do
         if type(k) == "number" then
            ret =  ret .. serialise_table(v, nil, skipnewlines, depth + 1) .. "," .. (not skipnewlines and "\n" or "")
         else
            ret =  ret .. serialise_table(v, k, skipnewlines, depth + 1) .. "," .. (not skipnewlines and "\n" or "")
         end
      end
      ret = ret .. string.rep(" ", depth) .. "}"
   elseif type(val) == "number" then
      ret = ret .. tostring(val)
   elseif type(val) == "string" then
      ret = ret .. string.format("%q", val)
   elseif type(val) == "boolean" then
      ret = ret .. (val and "true" or "false")
   elseif type(val) == "nil" then
      ret = ret .. "nil"
   else
      ret = ret .. "\"[inserializeable datatype:" .. type(val) .. "]\""
   end

   return ret
end

local function save_to_json_stuff(data)
   local json_stuff = io.open("json_stuff.txt",'wb')
   if not json_stuff then
      info_msg(1, 2, "save_to_json_stuff's file open failed")
      return
   end
   json_stuff:write(data)
   json_stuff:close()
end

local function string_to_table(str)
   ret = {}
   if type(str) == "string" then
      for s in str:gmatch("[^,]+") do
         table.insert(ret, s)
      end
   else
      info_msg(2, 2, "String to table was called on "..type(str).." value")
   end
   return ret
end

-- only works for single-depth tables
function copy_table(t)
   if t == nil then
      return nil
   end
   local t2 = {}
   for k,v in pairs(t) do
     t2[k] = v
   end
   return t2
 end

local function get_id(node,api)
   return node..","..api
end

local function get_node_from_id(id)
   idstr = string_to_table(id)
   return idstr[1]
end

local function get_api_from_id(id)
   idstr = string_to_table(id)
   return idstr[2]
end

local function add_to_json_req(api, params, node)
   local param2 = copy_table(params)
   if param2 ~= nil then
      if param2[1] == "RN" then
         param2[1] = math.floor(node)
      elseif param2[1] == "DN" then
         param2[1] = math.floor(SLV_DEST_NODEID:get())
      end
   end
   local json = ""
   local params_str = ""
   if param2 == nil then
      json = string.format([[{"jsonrpc":"2.0","method":"%s","id":"%s"}]], api, get_id(node, api))
   else 
      for i = 1, #param2 do
         if #params_str > 0 then
            params_str = params_str .. ","
         end
         params_str = params_str .. string.format([["%u"]], param2[i])
      end  
      json = string.format([[{"jsonrpc":"2.0","method":"%s","params":[%s],"id":"%s"}]], api, params_str, get_id(node, api))
   end
   num_json_req = num_json_req + 1
   if #json_req > 0 then
      json_req = json_req .. ",\n"
   else
      log_to_json("\nNEW REQUEST ------------------------------------------------------------------\n")
   end
   json_req = json_req .. json
   REQUESTED_APIS_NODES = REQUESTED_APIS_NODES..node..","..api.." "
end

-- make a silvus API request
local function http_request()
   if sock then
      sock:close()
      sock = nil
   end
   sock = Socket(0)
   local node_ip = local_ip()
   if not sock:connect(node_ip, SLV_HTTP_PORT:get()) then
      info_msg(1, 2,"Failed to connect to " .. node_ip .. ":" .. math.floor(SLV_HTTP_PORT:get()))
      sock:close()
      sock = nil
      return nil
   end
   sock:set_blocking(true)

   log_to_json("num_json_req = "..num_json_req)

   if not json_req or num_json_req < 1 then
      info_msg(1, 2,"No json to send.")
      return
   end
   local json = json_req
   if num_json_req > 1 then
      json = "["..json_req.."]"
   end
   json_req = ""
   num_json_req = 0
   json = json .. "\n"
   
   local cmd = string.format([[POST /streamscape_api HTTP/1.1
Host: %s
User-Agent: lua
Connection: close
Content-Length: %u

]], node_ip, #json)
   cmd = string.gsub(cmd,"\n","\r\n")
   local full_cmd = cmd .. json
   -- sock:set_blocking(false)
   sock:send(full_cmd, #full_cmd)
   log_to_json("\nHTTP REQUEST SENT at "..nows().."\n"..full_cmd)
   http_reply = ""
   reply_start_time = millis()
   info_msg(3, 3, "Requested: "..REQUESTED_APIS_NODES)
   REQUESTED_APIS_NODES=""
end

local function check_response(result, name, expected_num)
   if (expected_num == 0 and ((#result % 3) ~= 0 or #result == 0)) or (expected_num ~= 0 and #result  ~= expected_num) then
      info_msg(2, 2, name.." expects #result = "..expected_num..". #result is "..#result)
      log_to_json("Fail: "..name.." could not process \n"..serialise_table(result))
      -- log_to_json(name.." could not process the above.")
      return true
   end
   return false
end

local function handle_response_noise_level(result, id)
   if check_response(result, "Noise level", 1) then
      return
   end
   local noise = tonumber(result[1])
   logger:write('SLNL','I,nid,noise','Nif', '#--', '---', nidname(id), id, noise)
   send_nvf(id, "SR_LOCNSE", "SR_REMNSE", noise)
end

local function handle_response_throughput(result, id)
   if check_response(result, "Link throughput", 1) then
      return
   end
   local link_tput = tonumber(result[1])
   logger:write('SLLT','I,nid,ltput','Nif', '#--', '---', nidname(id), id, link_tput)
   send_nvf(id, "SR_LOCTPUT", "SR_REMTPUT", link_tput)
end

local function handle_response_rssi(result, id)
   if check_response(result, "NBR RSSI", 4) then
      return
   end
   local rssi = { tonumber(result[1]), tonumber(result[2]), tonumber(result[3]), tonumber(result[4]) } 
   logger:write('SLNR','I,nid,r1,r2,r3,r4','Niffff', '#-----', '------', nidname(id), id, rssi[1], rssi[2], rssi[3], rssi[4])
   send_nvf(id, "SR_LRSSI", "SR_RRSSI", rssi)
end

local function handle_response_mcs(result, id)
   if check_response(result, "NBR MCS", 1) then
      return
   end
   local mcs = tonumber(result[1])
   logger:write('SLNM','I,nid,mcs','Nif', '#--', '---', nidname(id), id, mcs)
   send_nvf(id, "SR_LOCMCS", "SR_REMMCS", mcs)
end

local function handle_response_weakest_link(result, id)
   if check_response(result, "Weakest link", 4) then
      return
   end
   local wl1 = result[1]
   local wl2 = result[2]
   local snr = tonumber(result[3])
   local reuse = tonumber(result[4])
   local wl1n = nidname(wl1)
   local wl2n = nidname(wl2)
   local logid = wl1n.."_"..wl2n
   logger:write('SLWL','I,wl1n,wl1,wl2n,wl2,snr,reuse','NNiNiff', '#------', '-------', logid ,wl1n, wl1, wl2n, wl2, snr, reuse)
   send_nvf_single("SR_WKLKSNR", snr)
   send_nvf_single("SR_WKLKID1", wl1)
   send_nvf_single("SR_WKLKID2", wl2)
   send_nvf_single("SR_WKLKRU", reuse)
   opt_msg(OPTION_SHOW_WL_AND_NS, "Weaklink SNR="..snr.." Node1="..wl1n.." Node2="..wl2n.." RU="..reuse)
   checkaddnidintable(wl1)
   checkaddnidintable(wl2)
end

local function handle_response_network_status(result, id)
   if check_response(result, "Network status", 0) then
      return
   end
   local max_snr1 = -1
   local max_snr2 = -1
   local max_snr1_nid1 = ""
   local max_snr1_nid2 = ""
   local max_snr2_nid1 = ""
   local max_snr2_nid2 = ""
   for res = 1, #result/3 do
      local snri = (res-1)*3+3
      local nid1 = result[(res-1)*3+1]
      local nid2 = result[(res-1)*3+2]
      if type(nid1) ~= "string" or type(nid2) ~= "string" then
         log_to_json("Fail: ns: nid1 "..nid1.." is "..type(nid).." nid2 "..nid1.." is "..type(nid))
      end
      local snr = tonumber(result[snri])
      local idx1 = nidname(nid1).."_"..nidname(nid2)
      logger:write('SLNS','I,nid1,nid2,snr','Niif', '#---', '----', idx1, nid1, nid2, snr)

      -- fill the table to keep track of which nodes to request from
      checkaddnidintable(nid1)
      checkaddnidintable(nid2)

      -- update max calculations
      if snr > max_snr2 and (tonumber(nid1) == SLV_LOCAL_NODEID:get() or tonumber(nid2) == SLV_LOCAL_NODEID:get()) then
         max_snr2 = snr
         max_snr2_nid1 = nid1
         max_snr2_nid2 = nid2
      end
      if max_snr2 > max_snr1 then
         -- swap snrs
         local max_snr_tmp = max_snr2
         local max_snr_nid1_tmp = max_snr2_nid1
         local max_snr_nid2_tmp = max_snr2_nid2
         max_snr2 = max_snr1
         max_snr2_nid1 = max_snr1_nid1
         max_snr2_nid2 = max_snr1_nid2
         max_snr1 = max_snr_tmp
         max_snr1_nid1 = max_snr_nid1_tmp
         max_snr1_nid2 = max_snr_nid2_tmp
      end
   end
   -- send max SNRs
   if max_snr1 ~= -1 then
      send_nvf_single("SR_M1_SNR", max_snr1)
      send_nvf_single("SR_M1_NID1", max_snr1_nid1)
      send_nvf_single("SR_M1_NID2", max_snr1_nid2)
      opt_msg(OPTION_SHOW_WL_AND_NS, "Max1 SNR="..max_snr1.." Node1="..nidname(max_snr1_nid1).." Node2="..nidname(max_snr1_nid2))
   else
      log_to_json("Fail: ns: Max_snr1 = -1")
   end
   if max_snr2 ~= -1 then
      send_nvf_single("SR_M2_SNR", max_snr2)
      send_nvf_single("SR_M2_NID1", max_snr2_nid1)
      send_nvf_single("SR_M2_NID2", max_snr2_nid2)
      opt_msg(OPTION_SHOW_WL_AND_NS, "Max2 SNR="..max_snr2.." Node1="..nidname(max_snr2_nid1).." Node2="..nidname(max_snr2_nid2))
   else
      log_to_json("Fail: ns: Max_snr2 = -1")
   end
   if SLV_INFO:get() > 2 then
      local tab = ""
      for i = 1, #NODEID_TABLE do
         tab = tab.." "..NODEID_TABLE[i].."("..nidname(NODEID_TABLE[i])..")"
      end
      info_msg(2, 2, "Seen "..#NODEID_TABLE.." nodes:"..tab)
   end
end

local function handle_response_streamscape_data(result)
   info_msg(1, 2, "Saving streamscape data")
   local str = serialise_table(result)
   save_to_json_stuff(str)
   info_msg(1, 2, "Saved streamscape data")
end

local function handle_response(rep)
   -- log_to_json("handle_response: rep="..serialise_table(rep, nil, true))
   local reps = #rep
   if #rep == 0 then
      reps = 1
   end
   for i = 1, reps do
      local result = nil
      local id = nil
      local api = nil
      if #rep == 0 then
         -- info_msg(2, 3,"Single response")
         -- log_to_json("handle_response: #rep="..#rep..": Using rep for result.")
         result = rep['result']
         id = get_node_from_id(rep['id'])
         api = get_api_from_id(rep['id'])
      end
      if result == nil and rep[i] ~= nil then
         -- log_to_json("#rep="..#rep..": Using rep["..i.."] for result.")
         result = rep[i]['result']
         id = get_node_from_id(rep[i]['id'])
         api = get_api_from_id(rep[i]['id'])
      end
      if result == nil then
         info_msg(2, 2,"Nil for result on ")
         log_to_json("Fail: Nil for result from  rep or rep["..i.."]")
         ::continue::
      end
      if not result then
         info_msg(2, 2,"No result")
         log_to_json("Fail: No result from  rep or  rep["..i.."]")
         ::continue::
      end
      if type(result) ~= "table" then
         info_msg(2, 2,"Result from reply is not a table.")
         log_to_json("Fail: Result from reply "..i.." is not a table.")
         ::continue::
      end
      if id == nil then
         info_msg(2, 2,"id from reply is nil.")
         log_to_json("Fail: id from reply "..i.." is nil.")
         ::continue::
      end
      if api == nil then
         info_msg(2, 2,"api from reply is nil.")
         log_to_json("Fail: api from reply "..i.." is nil.")
         ::continue::
      end
      if type(api) ~= "string" or type(id) ~= "string" then
         log_to_json("Fail: hr: api "..api.." is a "..type(api).."id "..id.." is a "..type(id))
         ::continue::
      end
      log_to_json("Handling API="..api.." ID="..id)
      if api == "network_status" then
         handle_response_network_status(result, id)
      elseif api == "noise_level" then
         handle_response_noise_level(result, id)
      elseif api == "link_throughput" then
         handle_response_throughput(result, id)
      elseif api == "nbr_rssi" then
         handle_response_rssi(result, id)
      elseif api == "nbr_mcs" then
         handle_response_mcs(result, id)
      elseif api == "weakest_link" then
         handle_response_weakest_link(result, id)
      elseif api == "streamscape_data" then
         handle_response_streamscape_data(result, id)
      else
         log_to_json("Fail: API issue - "..api..".")
         info_msg(2, 2, api.."is not a supported API.")
      end
   end
end

-- see if we have a API reply, parse it if so
local function check_reply() 
   if not sock then
      return
   end
   sock:set_blocking(true)
   local r = sock:recv(1024)
   if r then
      http_reply = http_reply .. r .."\r\n"..millis():toint().."\r\n"
   end
   if not http_reply then
      info_msg(1, 2, "No http reply")
      return
   end
   -- Check if we've finished
   local now = millis()
   -- must use a literal match
   if http_reply:find("Transfer-Encoding: chunked", 1, true) then
      if http_reply:find("\r\n0\r\n", 1, true) then
         -- transfer-encoding is chunked, and it ended with a 0 on a new line, which means it's finished.
      elseif reply_start_time and now - reply_start_time > SLV_REQ_CHU_TO:get() then
         info_msg(2, 2, "Transfer-Encoding is chunked but didn't finish before timeout")
         log_to_json("\nFail: HTTP REPLY RECEIVED at "..nows()..":\n"..http_reply.."\nAbove chunked reply timed out.")
         save_to_json_rep(http_reply)
         sock:close()
         sock = nil
         return
      else
         -- no full reply yet, so return early.
         return
      end
   elseif http_reply:find("Content-Length:",1,true) then
      local content_pos = http_reply:find("Content-Length:",1,true)+16
      local end_pos = http_reply:find("\n", content_pos, true)
      local len_expected = 10000
      if content_pos ~= nil and end_pos ~=nil then   
         len_expected = tonumber(http_reply:sub(content_pos, end_pos))
      end
      local start_pos = http_reply:find("\r\n\r\n", 1, true)
      local numchar = 0
      if start_pos ~= nil then
         numchar = #http_reply - start_pos + 1
      end
      -- now check if the content is the expected length
      if numchar >= len_expected then --find position of double new line, then count characters to end
         -- process the message
      elseif reply_start_time and now - reply_start_time > SLV_REQ_CHU_TO:get() then
         info_msg(2, 2, "Content-Length is seen but it didn't finish before timeout.")
         log_to_json("Fail: HTTP REPLY RECEIVED at "..nows()..":\n"..http_reply.."\nAbove non-chunked reply timed out.")
         save_to_json_rep(http_reply)
         sock:close()
         sock = nil
         return
      else
         -- no full reply yet, so return early.
         return
      end
   elseif reply_start_time and now - reply_start_time > SLV_REQ_TIMEOUT:get() then
      -- not chunked, which means we just use the timeout
      -- info_msg(2, 3, "Non-chunked finished. Processing.")
   else
      -- no full reply yet, so return early.
      return
   end
   sock:close()
   sock = nil
   log_to_json("\nHTTP REPLY RECEIVED at "..nows()..":\n"..http_reply)
   local json_body = ""
   local matching = false
   -- loop through each line in reply
   for s in http_reply:gmatch("[^\r\n]+") do
      -- check for the start of the table
      if not matching and (s:find('{',1,true) or s:find('[',1,true)) then
         matching = true
      end
      -- filter out hex numbers in between lines
      if matching and not tonumber(s,16) then
         json_body = json_body .. s
      end
   end
   log_to_json("JSON BODY: "..json_body.."\n")
   local success, rep = pcall(json.parse, json_body)
   if not success then
      info_msg(3, 2, "Json parse failed: json_body is "..json_body..".")
      log_to_json("Fail: Above reply was not parsed successfully.")
      save_to_json_rep(http_reply)
      return
   end
   if type(rep) ~= "table" then
      if type(rep) == "string" or type(rep) == "number" then
         info_msg(2, 2,"Reply is "..rep)
      else
         info_msg(2, 2,"Reply is a "..type(rep))
      end
      log_to_json("Fail: Above reply was not parsed successfully.")
      save_to_json_rep(http_reply)
      return
   end
   handle_response(rep)
end

local n = 0
local tot = #NODEID_TABLE*#http_request_table-1
local have_network_status = false
local req_max = SLV_REQ_MAX:get()
local tot_req = tot
log_to_json("Silvus script starting.")
log_to_json("Options set are: "..tostring(opt_set(OPTION_NS_SEP)).." "..tostring(opt_set(OPTION_LOG_GCS_TEXT_LT3)).." "..tostring(opt_set(OPTION_LOG_GCS_TEXT)))

-- update called at 20Hz
local function update()
   if SLV_ENABLE:get() <= 0 then
      return
   end
   if sock then
      check_reply()
      return
   end

   local now = millis()

   if n > tot then
      n = 0
      tot = #NODEID_TABLE*#http_request_table-1
      if SLV_REQ_MAX:get() > tot then
         req_max = tot_req
      end
      info_msg(3, 3,"Restarting n. Tot="..tot.." tot_req="..tot_req)
      log_to_json("Tot="..tot.." tot_req="..tot_req)
      tot_req = tot
   end

   local flush_period_ms = 5000.0
   if json_log and (not last_flush_ms or now - last_flush_ms >= flush_period_ms) then
      last_flush_ms = now
      info_msg(3, 3, "Flushing json log")
      json_log:flush()
   end

   local req = (n % #http_request_table)+1
   local nidi = (n // #http_request_table)+1  -- integer division

   local comb_req = (SLV_OPTIONS:get() & OPTION_NS_SEP) == 0
   local no_nw = not have_network_status and (http_request_table[req][1] ~= "network_status" or math.floor(NODEID_TABLE[nidi]) ~= SLV_LOCAL_NODEID:get())
   local empty = num_json_req < 1
   local sep_req = (SLV_OPTIONS:get() & OPTION_NS_SEP)~=0 and (no_nw or empty)
   local req_space = num_json_req < req_max

   if req_space and (comb_req or sep_req) then
      -- call each http request for each node
      local node = NODEID_TABLE[nidi]
      local api = http_request_table[req][1]
      local params_layout = http_request_table[req][2]
      local do_local_or_single = (http_request_table[req][3] and (math.floor(node) == SLV_LOCAL_NODEID:get()))
      local do_remote = (http_request_table[req][4] and (math.floor(node) ~= SLV_LOCAL_NODEID:get()))
      if type(node) ~= "string" then
         log_to_json("Fail: main: node "..node.." is a "..type(node))
      end
      if do_local_or_single or do_remote then
         info_msg(4, 3, "RN="..node.."("..nidname(node)..") API="..api.." n="..n.." tot="..tot.." tab="..#NODEID_TABLE.." nidi="..nidi.." req="..req.." dls="..tostring(do_local_or_single).." dr="..tostring(do_remote))
         add_to_json_req(api, params_layout, node)
         if api == "network_status" then
            have_network_status = true
         end
      else
         tot_req = tot_req - 1
         info_msg(4, 3, "SKIPPED - RN="..node.."("..nidname(node)..") API="..api.." n="..n.." tot="..tot.." tab="..#NODEID_TABLE.." nidi="..nidi.." req="..req.." dls="..tostring(do_local_or_single).." dr="..tostring(do_remote))
      end
      n = n+1
   else
      -- if req_space then
      --    log_to_json("Req not added:\nNo_nw="..tostring(no_nw).." because: not "..tostring(have_network_status).." and "..http_request_table[req][1].."~= 'network_status' or\n"..
      --    "nw_and_empty="..tostring(nw_and_empty).." because: "..http_request_table[req][1].."== 'network_status' and num_json_req:"..num_json_req.." < 1")
      -- end
      local period_ms = 1000.0 / SLV_RATE:get()
      if not last_request_ms or now - last_request_ms >= period_ms then
         if num_json_req > 0 then
            last_request_ms = now
            http_request()
            have_network_status = false
         end
      end
   end
end

-- wrapper around update(). This calls update() at 20Hz,
-- and if update faults then an error is displayed, but the script is not
-- stopped
function protected_wrapper()
  local success, err = pcall(update)
  if not success then
     gcs:send_text(0, "Internal Error: " .. err)
     -- when we fault we run the update function again after 1s, slowing it
     -- down a bit so we don't flood the console with errors
     return protected_wrapper, 1000
  end
  return protected_wrapper, 50
end

return protected_wrapper,100
