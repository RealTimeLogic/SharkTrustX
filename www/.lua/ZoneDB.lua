local fmt, sbyte, tinsert, tunpack = string.format, string.byte, table.insert, table.unpack
local su = require "sqlutil"
local rcBridge = require "RevConnBridge"

-- Storage diagnostics have no request context or email side effects.
local function dbLog(message,...)
   tracep(false,0,"SharkTrustX: "..message,...)
end

-- 64 byte hex key
local function createHexKey(bytes)
   return ba.rndbs(bytes):gsub(".", function(x) return fmt("%02x", sbyte(x)) end)
end

-- Encapsulation of the connection used exclusively for writing
-- dbExec(sql, noCommit, func)  -- Async DB insert with optional callback
local env, dbExec, dbTask =
   (function()
   local env, wconn = io:dofile(".lua/CreateDB.lua",_ENV)() -- Requires env:io
   assert(env, fmt("Cannot open zones.db: %s", wconn))
   assert(wconn:execute "PRAGMA foreign_keys = on;")
   assert(wconn:setautocommit "IMMEDIATE")

   local function commit()
      while true do
         local ok, err = wconn:commit "IMMEDIATE"
         if ok then return true end
         if err ~= "BUSY" then
            dbLog("Database commit failed:",err)
            return nil,err
         end
         ba.sleep(10)
      end
   end

   local function checkExec(sql, ok, err, err2)
      if not ok then
         -- SQL statements may contain zone, device, or credential material.
         dbLog("SQL operation failed:", err2 or err)
      end
   end

   local dbthread = ba.thread.create()
   local function dbExec(sql, noCommit, func)
      dbthread:run(
         function()
            local ok,err,err2=true
            if sql then
               ok,err,err2=wconn:execute(sql)
               checkExec(sql,ok,err,err2)
            end
            if ok and not noCommit then ok,err=commit() end
            if func then func(ok and true or false,err2 or err) end
         end
      )
   end
   local function dbTask(task,func)
      dbthread:run(
         function()
            local ok,result=pcall(task,wconn,commit)
            if not ok then
               dbLog("Database transaction failed")
               local callOk,rollbackOk=pcall(function() return wconn:rollback "IMMEDIATE" end)
               if not callOk or not rollbackOk then
                  dbLog("Database rollback failed")
               end
            end
            if func then func(ok,result) end
         end
      )
   end
   return env, dbExec, dbTask
end)()

local quote = env.quotestr

local function quotedNowTime()
   return quote(ba.datetime"NOW":tostring())
end


-- Open/close connections used exclusively for reading.
local function openConn()
   local x, conn = su.open(env, "zones")
   if conn then conn:setbusytimeout(10000) end
   return conn
end
local function closeConn(conn)
   conn:close()
end

-- Wraps around  openConn/closeConn and "sqlutil.lua"'s iterator
-- Note, when tab=false: The iterator can at most return one element
local function sqlIter(sql,tab)
   local conn = openConn()
   local next = su.iter(conn, sql, tab)
   return function()
      local t, err = next()
      if t then return t end
      if err then dbLog("SQL read failed:", err) end
      closeConn(conn)
   end
end

-- can return one element, one column or a table
local function dbFind(tab, sql)
   local conn = openConn()
   local x, err = true == tab and su.findt(conn, sql, {}) or su.find(conn, sql)
   if not x and err then dbLog("SQL read failed:",err) end
   closeConn(conn)
   return x
end

-------------------------------  READING  ------------------------------------

local function getZoneKey(zname)
   return dbFind(false, fmt("%s%s%s", "zkey FROM zones WHERE zname=", quote(zname), " COLLATE NOCASE"))
end

local function zidGetZoneT(zid)
   return dbFind(true, fmt("%s%s", "* FROM zones WHERE zid=", zid))
end
local function znameGetZoneT(zname)
   local t=dbFind(true, fmt("%s%s%s", "* FROM zones WHERE zname=", quote(zname), " COLLATE NOCASE"))
   if t then
      t.autoReg = t.autoReg == "1"
      t.sso = t.sso == "1"
   end
   return t
end
local function zkeyGetZoneT(zkey)
   return dbFind(true, fmt("%s%s%s", "* FROM zones WHERE zkey=", quote(zkey), " COLLATE NOCASE"))
end

local function getZoneName(zkey)
   return dbFind(false, fmt("%s%s%s", "zname FROM zones WHERE zkey=", quote(zkey), " COLLATE NOCASE"))
end

local function getZid4Zone(zkey)
   return dbFind(false, fmt("%s%s%s", "zid FROM zones WHERE zkey=", quote(zkey), " COLLATE NOCASE"))
end

-- Returns table with keys 'did,name,dkey,localAddr,wanAddr,dns,info,zid'
local function keyGetDeviceT(dkey)
   return dbFind(true, fmt("%s%s%s", "* FROM devices WHERE dkey=", quote(dkey), " COLLATE NOCASE"))
end

local function credentialHashGetDeviceT(hash)
   return dbFind(true, fmt("%s%s", "* FROM devices WHERE v2credHash=", quote(hash)))
end

local function nameGetDeviceT(zid, name)
   return dbFind(true, fmt("%s%s and name=%s%s", "* FROM devices WHERE zid=", zid, quote(name), " COLLATE NOCASE"))
end

local function countDevices4Zone(zid)
   return tonumber(dbFind(false, fmt("%s%s", "count(*) FROM devices WHERE zid=", zid)))
end

-- Returns iterator, which returns a table with all of the zone's keys/vals
-- zid can be the zone ID (zid) or the zone key (zkey)
local function getDevices4ZoneT(zid,includeArchived)
   zid = "string" == type(zid) and #zid == 64 and getZid4Zone(zid) or zid
   local sql = fmt("* FROM devices WHERE zid=%s%s ORDER BY wanAddr,name ASC",
      zid,includeArchived and "" or " AND archived=0")
   return sqlIter(sql, true)
end

-- Get all devices for zone that are part of the WAN "wanAddr"
--Returns iterator, which returns devT
local function getDevices4Wan(zid, wanAddr)
   local sql = fmt("* FROM devices WHERE wanAddr=%s AND zid=%s AND archived=0 ORDER BY name ASC",
      quote(wanAddr),zid)
   return sqlIter(sql,true)
end

-- Get all devices a regular user has access to
-- Returns:
--   if tab=true: a table where key=did,val=true
--   if not tab: an iterator, which returns a table with all of the zone's keys/vals
local function getDevices4User(uid,tab)
   local sql =
      fmt(
      "%s%s%s%s",
      tab and "devices.did" or "*",
      " FROM devices INNER JOIN UsersDevAccess ON devices.did == UsersDevAccess.did WHERE UsersDevAccess.uid=",
      uid,
      tab and " ORDER BY wanAddr,name ASC" or " AND devices.archived=0 ORDER BY wanAddr,name ASC"
   )
   if tab then
      local t={}
      local conn = openConn()
      local next = su.iter(conn, sql)
      local did,err = next()
      while did do
         t[did] = true
         did,err = next()
      end
      if err then dbLog("Device access query failed:", err) end
      closeConn(conn)
      return t
   end
   return sqlIter(sql, true)
end


-- Returns iterator, which returns zid,zname,zkey
local function getZonesT()
   local conn = openConn()
   local sql = "zid,zname,zkey FROM zones"
   local next = su.iter(conn, sql)
   return function()
      local zid, zname, zkey = next()
      if zid then return zid, zname, zkey end
      if zname then dbLog("Zone query failed:", zname) end
      closeConn(conn)
   end
end

local function getAutoReg(zid)
   local enabled = dbFind(false, fmt("%s%s", "autoReg FROM zones WHERE zid=",zid))
   return enabled == "1"
end

local function getSsoEnabled(zid)
   local enabled = dbFind(false, fmt("%s%s", "sso FROM zones WHERE zid=",zid))
   return enabled == "1"
end

local function getSsoCfg(zid)
   local cfg = dbFind(false, fmt("%s%s", "ssocfg FROM zones WHERE zid=",zid))
   return cfg and ba.json.decode(cfg)
end


-- Returns table array with all wan addresses for zone ID
local function getWanL(zid)
   local conn = openConn()
   local list = {}
   local sql = fmt("DISTINCT wanAddr FROM devices WHERE archived=0 AND zid=%s", zid)
   for wanAddr in su.iter(conn, sql) do
      tinsert(list, wanAddr)
   end
   closeConn(conn)
   return list
end

-- Returns iterator, which returns uid,email,regTime,accessTime,poweruser
local function getUsers(zid)
   local conn = openConn()
   local sql = fmt("%s%s","uid,email,regTime,accessTime,poweruser FROM users WHERE zid=", zid)
   local next = su.iter(conn, sql)
   return function()
      local uid,email,regTime,accessTime,poweruser = next()
      if uid then return uid,email,regTime,accessTime,poweruser  == "1" end
      if email then dbLog("User query failed:", email) end
      closeConn(conn)
   end
end


-- Get user info by email addr.
-- Returns userT
local function getUserT(zid, email)
   local uT =
      dbFind(true, fmt("%s%s%s%s%s", "* FROM users WHERE zid=", zid, " AND email=", quote(email), " COLLATE NOCASE"))
   if uT then
      uT.poweruser = uT.poweruser ~= "0"
   end
   return uT
end

-------------------------------  WRITING  ------------------------------------

local function addZone(zname, admEmail, admPwd, func)
   if getZoneKey(zname) then
      dbLog("Zone already exists:",zname)
      return
   end
   local zkey
   while true do
      zkey = createHexKey(32)
      if not dbFind(false, fmt("%s%s%s", "zkey FROM zones WHERE zkey=", quote(zkey), " COLLATE NOCASE")) then
         break
      end
   end
   local now = quotedNowTime()
   dbExec(
      fmt(
         "%s(%s,%s,%s,%s,%s,%s,%s,0)",
         "INSERT INTO zones (zname,regTime,accessTime,admEmail,admPwd,zkey,zsecret,autoReg) VALUES",
         quote(zname),
         now,
         now,
         quote(admEmail),
         quote(admPwd),
         quote(zkey),
         quote(createHexKey(32))
      ),
      false,
      func
   )
   -- Return a simplified zoneT. We just need these values for bindzonedb()
   return {zname = zname, zkey = zkey, zid = 0}
end

local function updateAdmPwd(zid, admPwd)
   dbExec(fmt("UPDATE zones SET admPwd=%s WHERE zid=%s", quote(admPwd), zid))
end

local function updateUSerPwd(zid, email, pwd)
   dbExec(fmt("UPDATE users SET pwd=%s WHERE zid=%s AND email=%s COLLATE NOCASE", quote(pwd), zid, quote(email)))
end

local function setAutoReg(zid, enable, func)
   dbExec(fmt("UPDATE zones SET autoReg=%d WHERE zid=%s", enable and 1 or 0, zid),false,func)
end

local function setSsoEnabled(zid, enable, func)
   dbExec(fmt("UPDATE zones SET sso=%d WHERE zid=%s", enable and 1 or 0, zid),false,func)
end

local function setSsoCfg(zid, tab, func)
   dbExec(fmt("UPDATE zones SET ssocfg=%s WHERE zid=%s", quote(ba.json.encode(tab)), zid),false,func)
end

local function zoneRname(zid, rname, func) -- revcon prefix
   if not rname then
      return dbFind(false,fmt("%s%s%s","rname FROM zones WHERE zid=",zid," COLLATE NOCASE")) or ""
   end
   dbExec(fmt("UPDATE zones SET rname=%s WHERE zid=%s", quote(rname), zid),false,func)
end

local function setDevRname(did, rname, func) -- revcon prefix
   dbExec(fmt("UPDATE devices SET rname=%s WHERE did=%s", quote(rname), did),false,func)
end


local function removeZone(zkey,func)
   local zid = getZid4Zone(zkey)
   if not zid then
      dbLog("Zone not found")
      return
   end
   local devsL={}
   for devT in getDevices4ZoneT(zid,true) do
      tinsert(devsL, devT)
   end
   for _,devT in ipairs(devsL) do
      dbExec(fmt("%s%s", "DELETE FROM UsersDevAccess WHERE did=", devT.did), true)
      rcBridge.removeDevice(devT.dkey)
   end
   dbExec(fmt("%s%s", "DELETE FROM devices WHERE zid=", zid), true)
   dbExec(fmt("%s%s", "DELETE FROM users WHERE zid=", zid), true)
   dbExec(fmt("%s%s", "DELETE FROM zones WHERE zid=", zid),false,func)
end

local function removeUsers(uidL)
   for _,uid in pairs(uidL) do
      dbExec(fmt("%s%s", "DELETE FROM UsersDevAccess WHERE uid=", uid), true)
      dbExec(fmt("%s%s", "DELETE FROM Users WHERE uid=", uid), true)
   end
   dbExec() -- Commit
end


local function addDevice(zkey, name, rname, localAddr, wanAddr, dns, info, func)
   local zid = getZid4Zone(zkey)
   if not zid then
      dbLog("Zone not found")
      return
   end
   if dbFind(false, fmt("%s%s AND name=%s%s", "dkey FROM devices WHERE zid=", zid, quote(name), " COLLATE NOCASE")) then
      dbLog("Device already exists:",name)
      return
   end

   local dkey
   while true do
      dkey = createHexKey(10)
      if not dbFind(false, fmt("%s%s%s", "dkey FROM devices WHERE dkey=", quote(dkey), " COLLATE NOCASE")) then
         break
      end
   end
   local now = quotedNowTime()
   dbExec(
      fmt(
         "%s(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)",
         "INSERT INTO devices (name,rname,dkey,localAddr,wanAddr,dns,info,regTime,accessTime,zid) VALUES",
         quote(name),
         quote(rname),
         quote(dkey),
         quote(localAddr),
         quote(wanAddr),
         quote(dns),
         quote(info),
         now,
         now,
         zid
      ),
      false,
      func
   )
   return dkey
end

local function addDeviceV2(zkey, name, rname, localAddr, wanAddr, dns, info, credentialHash, func)
   local zid = getZid4Zone(zkey)
   if not zid then
      dbLog("Zone not found")
      return
   end
   if dbFind(false, fmt("%s%s AND name=%s%s", "dkey FROM devices WHERE zid=", zid, quote(name), " COLLATE NOCASE")) then
      dbLog("Device already exists:",name)
      return
   end

   local dkey
   while true do
      dkey = createHexKey(10)
      if not dbFind(false, fmt("%s%s%s", "dkey FROM devices WHERE dkey=", quote(dkey), " COLLATE NOCASE")) then
         break
      end
   end
   local now = quotedNowTime()
   local function completed(ok, err)
      if func then func(ok, err, dkey) end
   end
   dbExec(
      fmt(
         "%s(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)",
         "INSERT INTO devices (name,rname,dkey,localAddr,wanAddr,dns,info,v2credHash,v2credCreated,regTime,accessTime,zid) VALUES",
         quote(name),
         quote(rname),
         quote(dkey),
         quote(localAddr),
         quote(wanAddr),
         quote(dns),
         quote(info),
         quote(credentialHash),
         now,
         now,
         now,
         zid
      ),
      false,
      completed
   )
   return dkey
end

local function updateAddress4Device(dkey, localAddr, wanAddr, dns, func)
   dbExec(
      fmt(
         "UPDATE devices SET localAddr=%s, wanAddr=%s, dns=%s, accessTime=%s WHERE dkey=%s",
         quote(localAddr),
         quote(wanAddr),
         quote(dns),
         quotedNowTime(),
         quote(dkey)
      ),
      false,
      func
   )
end

local function updateTime4Device(dkey, func)
   dbExec(fmt("UPDATE devices SET accessTime=%s WHERE dkey=%s", quotedNowTime(), quote(dkey)),false,func)
end

-- Only an authenticated current-protocol check-in can clear the archive flag.
-- Recheck the binding on the writer so deletion always wins over a late request.
local function checkIn(devT,ip,peer,dns,func)
   dbTask(function(conn,commit)
      local where=fmt("did=%d AND zid=%d AND dkey=%s AND v2credHash=%s",
         assert(tonumber(devT.did)),assert(tonumber(devT.zid)),quote(devT.dkey),quote(devT.v2credHash))
      local archived=assert(su.find(conn,"archived FROM devices WHERE "..where))
      local fields=ip and fmt("localAddr=%s, dns=%s, ",quote(ip),quote(dns)) or ""
      assert(conn:execute(fmt("UPDATE devices SET %swanAddr=%s, accessTime=%s, archived=0 WHERE %s",
         fields,quote(peer),quotedNowTime(),where))==1)
      assert(commit())
      return tonumber(archived)==1
   end,function(ok,restored) func(ok,nil,ok and restored) end)
end

local function removeDevice(dkey, func, archive)
   local device=keyGetDeviceT(dkey)
   if not device or archive and not device.v2credHash then
      if func then func(false,"not found") end
      return
   end
   dbTask(function(conn,commit)
      local did=assert(tonumber(device.did))
      local where=fmt("did=%d AND dkey=%s AND zid=%d",did,quote(dkey),assert(tonumber(device.zid)))
      if archive then
         assert(conn:execute("UPDATE devices SET archived=1 WHERE "..where.." AND v2credHash IS NOT NULL")==1)
      else
         assert(conn:execute("DELETE FROM UsersDevAccess WHERE did="..did))
         assert(conn:execute("DELETE FROM devices WHERE "..where)==1)
      end
      assert(commit())
      local bridgeOk,bridgeErr=pcall(rcBridge.removeDevice,dkey)
      if not bridgeOk then dbLog("Reverse-connection cleanup failed:",bridgeErr) end
   end,func)
end

-- Use the same zone, cutoff and archive filter in both the preview and the writer.
local function inactiveRows(conn,zid,cutoff,mode)
   local filter=mode=="deleteArchived" and " AND archived=1" or ""
   return su.iter(conn,fmt(
      "did,name,dkey,accessTime,localAddr,archived,v2credHash IS NOT NULL AS recoverable "..
      "FROM devices WHERE zid=%s AND accessTime < %s%s ORDER BY accessTime,name COLLATE NOCASE",
      zid,quote(cutoff),filter),true)
end

local function getInactiveDevices(zid,cutoff,mode)
   local conn=openConn()
   local rows={}
   local next=inactiveRows(conn,zid,cutoff,mode)
   while true do
      local row,err=next()
      if not row then
         closeConn(conn)
         if err then
            dbLog("Inactive-device query failed:",err)
            return nil,err
         end
         return rows
      end
      local _,active=rcBridge.getDevInfo(row.dkey)
      if not active then rows[#rows+1]=row end
   end
end

local function changeInactiveDevices(zid,cutoff,eligible,mode,func)
   dbTask(function(conn,commit)
      assert(mode=="archive" or mode=="delete" or mode=="deleteArchived")
      local rows={}
      local next=inactiveRows(conn,zid,cutoff,mode)
      while true do
         local row,err=next()
         if not row then
            if err then error(err) end
            break
         end
         local _,active=rcBridge.getDevInfo(row.dkey)
         -- A deleted row's numeric id can be reused. Match the original device and state.
         local item=eligible[row.dkey]
         if not active and item and item.accessTime==row.accessTime and item.archived==row.archived
            and (mode~="archive" or (tonumber(row.recoverable)==1 and tonumber(row.archived)==0)) then
            rows[#rows+1]=row
         end
      end

      if #rows > 0 then
         local ids={}
         for _,row in ipairs(rows) do ids[#ids+1]=assert(tonumber(row.did)) end
         local idList=table.concat(ids,",")
         local where=fmt(" WHERE zid=%s AND did IN (%s) AND accessTime < %s",zid,idList,quote(cutoff))
         if mode=="archive" then
            assert(conn:execute("UPDATE devices SET archived=1"..where.." AND archived=0 AND v2credHash IS NOT NULL")==#rows)
         else
            assert(conn:execute("DELETE FROM UsersDevAccess WHERE did IN ("..idList..")"))
            assert(conn:execute("DELETE FROM devices"..where)==#rows)
         end
      end
      local ok,err=commit()
      if not ok then error(err) end
      for _,row in ipairs(rows) do
         local bridgeOk,bridgeErr=pcall(rcBridge.removeDevice,row.dkey)
         if not bridgeOk then dbLog("Reverse-connection cleanup failed:",bridgeErr) end
      end
      return rows
   end,func)
end

local function addUser(zid, email, pwd, poweruser, func)
   local now=quotedNowTime()
   dbExec(
      fmt(
         "%s(%s,%s,%s,%s,%d,%s)",
         "INSERT INTO users (email,pwd,regTime,accessTime,poweruser,zid) VALUES",
         quote(email),
         quote(pwd),
         now,
         now,
         poweruser and 1 or 0,
         zid
      ),
      false,
      func
   )
end

local function setUserAccessTime(uid)
   dbExec(fmt("UPDATE users SET accessTime=%s WHERE uid=%s", quotedNowTime(), uid))
end

local function setPoweruser(uid, poweruser)
   dbExec(fmt("UPDATE users SET poweruser=%d WHERE uid=%s", poweruser and 1 or 0, uid))
end

-- Create an entry in UserDevAccess if the entry does not exist
local function createUserDevAccess(uid,did,noCommit)
      -- Execute UPSERT
      dbExec(
         fmt(
            "%s(%s,%s)%s",
            "INSERT INTO UsersDevAccess (did,uid) VALUES",
            did,
            uid,
            "ON CONFLICT (did,uid) DO NOTHING"
         ),
         noCommit
      )
end

-- Auto set user access for all devices part of "wanAddr".
-- This function is called when user logs in.
local function setUserAccess4Wan(zid, uid, wanAddr)
   for devT in getDevices4Wan(zid, wanAddr) do
      createUserDevAccess(uid,devT.did, true)
   end
   dbExec() -- Commit
end

-- Create or delete an entry in UsersDevAccess
local function setDevAccess4User(uid,did,enable)
   if enable then
      createUserDevAccess(uid,did)
   else
      dbExec(fmt("%s uid=%s and did=%s", "DELETE FROM UsersDevAccess WHERE", uid,did))
   end
end

return {
   addDevice = addDevice, -- (zkey, name, rname, localAddr, wanAddr, dns, info, func)
   addDeviceV2 = addDeviceV2,
   addUser = addUser, -- (zid, email, pwd, poweruser)
   addZone = addZone, -- (zname, admEmail, admPwd, func)
   countDevices4Zone = countDevices4Zone, -- (zid)
   getAutoReg=getAutoReg, -- (zid)
   getSsoEnabled=getSsoEnabled, -- (zid)
   getSsoCfg=getSsoCfg, -- (zid)
   getDevices4User=getDevices4User, -- (uid)
   getDevices4Wan = getDevices4Wan, -- (zid, wanAddr)
   getDevices4ZoneT = getDevices4ZoneT, -- (zid)
   getInactiveDevices=getInactiveDevices, -- (zid, cutoff, mode)
   getUserT = getUserT, -- (zid, email)
   getUsers=getUsers, -- (zid)
   getWanL = getWanL, -- (zid)
   getZid4Zone = getZid4Zone, -- (zkey)
   getZoneKey = getZoneKey, -- (zname)
   getZoneName = getZoneName, -- (zkey)
   getZonesT = getZonesT, -- ()
   zoneRname=zoneRname,
   setDevRname=setDevRname,
   keyGetDeviceT = keyGetDeviceT, -- (dkey)
   credentialHashGetDeviceT = credentialHashGetDeviceT,
   nameGetDeviceT = nameGetDeviceT, -- (zid, name)
   checkIn = checkIn,
   removeDevice = removeDevice, -- (dkey, func, archive)
   changeInactiveDevices=changeInactiveDevices, -- (zid, cutoff, eligible, mode, func)
   removeUsers=removeUsers, -- (uidL)
   removeZone = removeZone, -- (zkey)
   setAutoReg=setAutoReg, -- (zid, enable)
   setSsoEnabled=setSsoEnabled, -- (zid, enable)
   setSsoCfg=setSsoCfg, -- (zid, lua-table)
   setDevAccess4User=setDevAccess4User, -- (uid,did,enable)
   setUserAccessTime=setUserAccessTime , -- (uid)
   setPoweruser=setPoweruser, -- (uid, poweruser)
   setUserAccess4Wan = setUserAccess4Wan, -- (zid, uid, wanAddr)
   updateAddress4Device = updateAddress4Device, -- (dkey, localAddr, wanAddr, dns, func)
   updateAdmPwd = updateAdmPwd, -- (zid, admPwd)
   updateTime4Device = updateTime4Device, -- (dkey)
   updateUSerPwd = updateUSerPwd, -- (zid, email, pwd)
   zidGetZoneT = zidGetZoneT, -- (zid)
   zkeyGetZoneT = zkeyGetZoneT, -- (zkey)
   znameGetZoneT = znameGetZoneT -- (zname)
}
