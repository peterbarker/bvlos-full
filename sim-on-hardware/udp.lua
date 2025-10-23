--[[
    script to log modem status from AT+CPSI? commands coming in over UDP
--]]

local MAV_SEVERITY = {EMERGENCY=0, ALERT=1, CRITICAL=2, ERROR=3, WARNING=4, NOTICE=5, INFO=6, DEBUG=7}
local send_counter = 0
local send_error_counter = 0
local rx_counter = 0
PARAM_TABLE_KEY = 72
PARAM_TABLE_PREFIX = "MODEM_"


-- add a parameter and bind it to a variable
function bind_add_param(name, idx, default_value)
    assert(param:add_param(PARAM_TABLE_KEY, idx, name, default_value), string.format('could not add param %s', name))
    return Parameter(PARAM_TABLE_PREFIX .. name)
end

-- Setup Parameters
assert(param:add_table(PARAM_TABLE_KEY, PARAM_TABLE_PREFIX, 7), 'modem: could not add param table')

-- assert(param:add_table(PARAM_TABLE_KEY, "MODEM_", 30), 'could not add param table')
-- assert(param:add_param(PARAM_TABLE_KEY, 1,  'BANDS', -1), 'could not add BANDS')

local MODEM_ENABLE = bind_add_param('ENABLE',  1, 0)
if MODEM_ENABLE:get() == 0 then
   return
end

local MODEM_IP = { bind_add_param('IP0', 2, 192),
                     bind_add_param('IP1', 3, 168),
                     bind_add_param('IP2', 4, 144),
                     bind_add_param('IP3', 5, 1) }
local MODEM_PORT = bind_add_param('PORT',  6, 7071)
local LTE_BANDS = bind_add_param('BANDS',  7, -1)

local lte_bands = LTE_BANDS:get()
local system_mode = ""
local operation_mode = ""
local tower_id = -1
local cell_id = -1
local prev_band

gcs:send_text(MAV_SEVERITY.INFO, "modem_log: starting")

local function get_ip()
    return string.format("%u.%u.%u.%u", MODEM_IP[1]:get(), MODEM_IP[2]:get(), MODEM_IP[3]:get(), MODEM_IP[4]:get())
 end

local sock_udp = Socket(1)
-- local sock_udp_in = Socket(1)
-- local sock_udp_echo = Socket(2)
-- assert(sock_udp_in:bind("0.0.0.0", MODEM_PORT:get()))
-- assert(sock_udp:connect("192.168.144.1", 7071))


--[[
    with thanks to https://stackoverflow.com/questions/19262761/lua-need-to-split-at-comma
--]]
function str_split(s, inSplitPattern, outResults)
  if not outResults then
    outResults = {}
  end
  local theStart = 1
  local theSplitStart, theSplitEnd = string.find(s, inSplitPattern, theStart)
  while theSplitStart do
    table.insert( outResults, string.sub(s, theStart, theSplitStart-1))
    theStart = theSplitEnd + 1
    theSplitStart, theSplitEnd = string.find(s, inSplitPattern, theStart)
  end
  table.insert( outResults, string.sub(s, theStart))
  return outResults
end


--[[
    with thanks to https://gist.github.com/kgriffs/124aae3ac80eefe57199451b823c24ec
--]]
function str_endswith(s, ending)
    return ending == "" or s:sub(-#ending) == ending
end

function do_cpsi(r)
-- +CPSI LTE example:
-- +CPSI: <System Mode>,<OperationMode>[,<MCC>-<MNC>,<TAC>,<SCellID>,<PCellID>,<FrequencyBand>,<earfcn>,<dlbw>,<ulbw>,<RSRQ>,<RSRP>,<RSSI>,<RSSNR>]
-- +CPSI: NO SERVICE,Online; OK

    -- if string.sub(r, 1, 21) ~= "AT+CPSI?; +CPSI: NO SERVICE," then 
    if #r < 8 or string.sub(r, 1, 8) ~= " +CPSI: " then
        gcs:send_text(MAV_SEVERITY.INFO, string.format("MODEM: bad CPSI: %s", r))
        return
    end

    -- remove leading string
    r = string.sub(r, 9, #r)

    local a = str_split(r, ",")
    if not a or #a < 2 then
        gcs:send_text(MAV_SEVERITY.INFO, string.format("MODEM: bad CPSI: %s", r)) 
        return
    end

    if #a < 2 then
        gcs:send_text(MAV_SEVERITY.INFO, string.format("MODEM: bad CPSI: %s", r)) 
        return
    end
    if a[1] ~= sysyem_mode or a[2] ~= operation_mode  then 
        sysyem_mode = a[1]
        operation_mode = a[2]
        gcs:send_text(MAV_SEVERITY.INFO, string.format("MODEM: mode change %s, %s", sysyem_mode, operation_mode))
    end

    

    if #a < 14 then 
        return
    end
    
    local tower = tonumber(a[5])
    -- gcs:send_text(MAV_SEVERITY.INFO, string.format("MODEM: tower %d", tower))
    if tower then
        if (tower >> 8) ~= tower_id then
            tower_id = tower >> 8
            gcs:send_text(MAV_SEVERITY.INFO, string.format("MODEM: tower change %d", tower_id))
        end
        if (tower & 0xff) ~= cell_id then
            cell_id = tower & 0xff
            gcs:send_text(MAV_SEVERITY.INFO, string.format("MODEM: cell change %d", cell_id)) 
        end 
    end

    band = str_split(a[7], "D")
    if band then
        band = tonumber(band[2])
    else
        band = 0
    end
    if prev_band ~= band then
        gcs:send_text(MAV_SEVERITY.INFO, string.format("MODEM: band change %d", band)) 
    end
    prev_band = band

    local RSRQ = tonumber(a[11])
    local RSRP = tonumber(a[12])
    local RSSI = tonumber(a[13])
    local RSSN = tonumber(a[14])
    gcs:send_named_float("RSRQ", RSRQ)
    gcs:send_named_float("RSRP", RSRP)
    gcs:send_named_float("RSSI", RSSI)
    gcs:send_named_float("RSSN", RSSN)
    gcs:send_named_float("band", band)
    gcs:send_named_float("tower_id", tower_id)
    logger:write('MDMI','RSRQ,RSRP,RSSI,RSSN,band,Twr','iiiiii', RSRQ,RSRP,RSSI,RSSN,band,tower_id)
end

--[[
    check for UDP input
--]]
local function check_input()
   
    local r = sock_udp:recv(1024)
    if not r then
        return false
    end

    -- gcs:send_text(MAV_SEVERITY.INFO, string.format("Got len: %d", #r))

    -- log raw strings
    local s1 = string.sub(r, 1, 64)
    local s2 = string.sub(r, 65, 128)
    logger:write('MDMR','R1,R2','ZZ', s1, s2) 

    local a = str_split(r, ";")

    if #a < 2 then
        gcs:send_text(MAV_SEVERITY.ERROR, string.format("MODEM: response error: '%s'", r))
        return false
    end
    -- check format
    if #a >= 3 and a[1] == "AT+CPSI?" and a[3] == " OK" then
        -- gcs:send_text(MAV_SEVERITY.INFO, string.format("got CPSI repose: %s", r))
        do_cpsi(a[2])
        return true
    elseif #a >= 2 and string.sub(a[1], 1, 8) == "AT+CNBP=" and a[2] == " OK" then 
        -- TODO validate we got the requested band change
        -- AT+CNBP=,0x0000000008000000; OK
        -- gcs:send_text(MAV_SEVERITY.INFO, string.format("got CNBP repose: %s", r))
        return true
    else
        gcs:send_text(MAV_SEVERITY.ERROR, string.format("MODEM: Unkown repose: %s", r))
        return false
    end 
    return true
end


--[[
    Send UDP output to modem
--]]
local function send_udp(s)
    if not sock_udp:is_connected() then
        if not sock_udp:connect(get_ip(), MODEM_PORT:get()) then
           gcs:send_text(MAV_SEVERITY.ERROR, string.format("MODEM: send_udp(%s,%d): failed to connect", get_ip(), MODEM_PORT:get()))
           return false
        end
  
        -- if not sock_udp:set_blocking(true) then
        --    gcs:send_text(MAV_SEVERITY.ERROR, string.format("MODEM: send_udp(%s,%d): failed to set blocking",  get_ip(), MODEM_PORT:get()))
        --    return
        -- end
    end
    -- local s = string.format("AT+CPSI?")
    local nsent = sock_udp:send(s, #s)
    if nsent ~= #s then
       
       return false
    -- else
    --    gcs:send_text(MAV_SEVERITY.INFO, string.format("AT command (%s): sent", s)) 
    end
    return true
end


--[[
    Test if a bit offset is set in the mask
--]]
local function test_bit_mask(b,mask)
    local t = string.format("%x", 1 <<(b-1))
    if #t > #mask then
        return false
    else
        local p = (#mask - #t + 1)
        local m1 = tonumber("0x" .. mask:sub(p,p))
        local t1 = tonumber("0x" .. t:sub(1,1))
        if m1 | t1 > m1 then
            return false
        end
    end
    return true
end


--[[
    Set the prefered band for the modem
    -1 sets the default for all supported bands 
--]]
local function set_modem_bands(b)
    if b == -1 then
        -- Enable all channels as the default (256 bit string)
        send_udp("AT+CNBP=,0x480000000000000000000000000000000000000000000042000007FFFFDF3FFF")
    elseif b > 0 and b <= 43 and test_bit_mask(b,"7FFFFDF3FFF") then
            -- set a single band (64 bit string)
            send_udp(string.format("AT+CNBP=,0x00000000%08x", 1 << (b-1)))
    else
        gcs:send_text(MAV_SEVERITY.ERROR, string.format("MODEM: unsupport LTE band: %d", b))
    end
end

local function update()
    if send_counter % 10 == 0 then
        if not send_udp("AT+CPSI?") then
            -- gcs:send_text(MAV_SEVERITY.ERROR, string.format("MODEM: AT command failed to send")
            send_error_counter = send_error_counter + 1
        else
            send_error_counter = 0
        end 
    end
    send_counter = send_counter + 1
    if send_error_counter > 0 and send_error_counter % 100 == 0 then
        gcs:send_text(MAV_SEVERITY.ERROR, string.format("MODEM: udp failed to send to %s:%d", get_ip(), MODEM_PORT:get()))
    end

    if not check_input() then
        rx_counter = rx_counter + 1 
        if rx_counter % 100 == 0 and send_error_counter == 0 then
            gcs:send_text(MAV_SEVERITY.ERROR, string.format("MODEM: no response from %s:%d", get_ip(), MODEM_PORT:get()))
        end
        
    else
        rx_counter = 0
    end

    if lte_bands ~= LTE_BANDS:get() then
        lte_bands = LTE_BANDS:get()
        gcs:send_text(MAV_SEVERITY.INFO, string.format("MODEM: LTE band change requested: %d", lte_bands))
        set_modem_bands(lte_bands)
    end 
    
    return update,100
end

return update,100
