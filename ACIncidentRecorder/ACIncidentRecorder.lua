local status,lastPath='Ready',''
local function report(msg) status=tostring(msg); pcall(ac.log, "[IncidentRecorder] "..status) end
local clock=0
-- CSP persists these values in the per-app settings, outside the installed app folder.
local defaultFolder=ac.dirname() .. '/recordings'
local replayFolder=ac.getFolder(ac.FolderID.Replays)
local prefs=ac.storage({outputFPS=30,secondsBefore=8,secondsAfter=6,exportFolder=defaultFolder,hudOverride=false,autoScan=true,stopPanelX=-1,stopPanelY=24,realTimeAudio=true,realTimeFPS=30,audioDelayMs=0,quality=2,cockpitEnabled=false,seatBackCm=20,seatHeightCm=3,seatPitchTenths=0,seatFov=60})
local function whole(value,default,lo,hi)
  local n=tonumber(value) or default
  if n~=n then n=default end
  return math.max(lo,math.min(hi,math.floor(n+0.5)))
end
local fps=whole(prefs.outputFPS,30,15,60)
local quality=whole(prefs.quality,2,1,3)
local realMode=prefs.realTimeAudio==true
local realFPS=whole(prefs.realTimeFPS,30,15,60)
local helperPath=ac.dirname()..'/ACIRCapture.exe'
local muxing=false
local folder=type(prefs.exportFolder)=='string' and prefs.exportFolder~='' and prefs.exportFolder or defaultFolder
local choosingFolder=false
local function ensureFolder(path)
  if not io.dirExists(path) then io.createDir(path) end
  assert(io.dirExists(path),'Cannot access export folder: '..path)
end
local function chooseExportFolder()
  if choosingFolder then return end
  choosingFolder=true
  local initial=io.dirExists(folder) and folder or ac.getFolder(ac.FolderID.ACDocuments)
  local ok,err=pcall(os.openFileDialog,{title='Choose recordings folder',folder=initial,defaultFolder=initial,flags=os.DialogFlags.PickFolders,okButtonLabel='Select folder'},function(e,path)
    choosingFolder=false
    if e then report('Folder selection: '..tostring(e)); return end
    if not path or path=='' then return end
    if not io.dirExists(path) then report('Folder not available: '..path); return end
    folder=path; prefs.exportFolder=path; report('Recordings folder saved')
  end)
  if not ok then choosingFolder=false; report(tostring(err)) end
end
local function u16(n) return string.char(n%256, math.floor(n/256)%256) end
local function u32(n) return u16(n%65536)..u16(math.floor(n/65536)%65536) end
local function dimensions(j)
  local p=3
  if j:sub(1,2)~='\255\216' then return end
  while p+8<=#j do
    if j:byte(p)~=255 then return end
    local m=j:byte(p+1)
    if m==255 then p=p+1 else
      if m==218 or m==217 then return end
      local a,b=j:byte(p+2,p+3); local n=a*256+b
      if n<2 then return end
      if m==192 or m==193 or m==194 then
        local h1,h2,w1,w2=j:byte(p+5,p+8)
        return w1*256+w2,h1*256+h2
      end
      p=p+2+n
    end
  end
end
local function write(f,...)
  local ok,err=f:write(...); if not ok then error(err or 'Disk write failed') end
end
local function appendFrame(c,j)
  local w,h=dimensions(j); assert(w and h,'Invalid JPEG')
  if not c.file then
    ensureFolder(c.folder)
    local base=c.folder..'/'..os.date('%Y%m%d_%H%M%S')..'_'..math.floor(clock*1000)
    base=base..'_ACIR'
    c.path=base..'.frames'
    local suffix=0
    while io.fileExists(c.path) or io.fileExists(c.path..'.part') do
      suffix=suffix+1; c.path=base..'_'..suffix..'.frames'
    end
    c.file=assert(io.open(c.path,'wb'))
    c.ownsCapture=true
    -- Optional standard Lua stdio buffer; some CSP file wrappers may not support it.
    pcall(function() c.file:setvbuf('full',2*1024*1024) end)
    c.w,c.h=w,h
    write(c.file,'ACIRJPG1')
  end
  assert(w==c.w and h==c.h,'Resolution changed during capture')
  -- A zero length repeats the previous image. Keep the timeline without
  -- writing the same JPEG twice. No AVI index or 32-bit file offsets.
  if j==c.previousJPEG then write(c.file,u32(0))
  else write(c.file,u32(#j),j); c.previousJPEG=j end
  c.n=c.n+1
end
local function sealFrames(c)
  assert(c.file and c.n>0,'No frames to save')
  assert(c.file:close()); c.file=nil; c.previousJPEG=nil
  return c.path
end
local function closeCapture(c)
  if c.file then pcall(function() c.file:close() end); c.file=nil end
end
local a,b=0,1
local extraDrivers={-1,-1,-1}
local mount={
  enabled=prefs.cockpitEnabled==true,
  back=whole(prefs.seatBackCm,20,-30,65),
  height=whole(prefs.seatHeightCm,3,-25,25),
  pitch=whole(prefs.seatPitchTenths,0,-200,200)/10,
  fov=whole(prefs.seatFov,60,35,100)
}
function mount.save()
  local pitch=whole(mount.pitch*10,0,-200,200)
  if prefs.cockpitEnabled~=mount.enabled then prefs.cockpitEnabled=mount.enabled end
  if prefs.seatBackCm~=mount.back then prefs.seatBackCm=mount.back end
  if prefs.seatHeightCm~=mount.height then prefs.seatHeightCm=mount.height end
  if prefs.seatPitchTenths~=pitch then prefs.seatPitchTenths=pitch end
  if prefs.seatFov~=mount.fov then prefs.seatFov=mount.fov end
end
-- The seat belongs to a car, but cockpit FOV is global. Never save to view.ini.
function mount.reset()
  local old=mount.original
  if not old then return true end
  local seatOK=pcall(ac.setOnboardCameraParams,old.index,old.seat,false)
  local fovOK=pcall(ac.setFirstPersonCameraFOV,old.fov)
  if not seatOK or not fovOK then
    mount.error='Could not restore the original cockpit. Check the seat and FOV.'
    return false
  end
  mount.original=nil
  return true
end
function mount.apply(i,sim)
  if not mount.enabled then assert(mount.reset(),mount.error); return end
  if mount.original and mount.original.index~=i then assert(mount.reset(),mount.error) end
  if not mount.original then
    local fov=sim.firstPersonCameraFOV
    assert(type(fov)=='number' and fov>0,'Cannot read original cockpit FOV')
    local v=assert(ac.getOnboardCameraParams(i),'Cannot read original seat')
    local p=v.position
    mount.original={index=i,fov=fov,seat=ac.SeatParams(vec3(p.x,p.y,p.z),v.pitch,v.yaw)}
  end
  local old=mount.original
  -- Replays can reset the seat or FOV after a seek. Always use the original
  -- snapshot for offsets, never the already adjusted position.
  local v=old.seat
  local p=v.position
  local y,z,pitch=p.y+mount.height/100,p.z-mount.back/100,v.pitch+mount.pitch
  local actual=ac.getOnboardCameraParams(i)
  if not actual or math.abs(actual.position.y-y)>0.0001 or math.abs(actual.position.z-z)>0.0001
      or math.abs(actual.pitch-pitch)>0.001 then
    ac.setOnboardCameraParams(i,ac.SeatParams(vec3(p.x,y,z),pitch,v.yaw),false)
  end
  if math.abs(sim.firstPersonCameraFOV-mount.fov)>0.01 then ac.setFirstPersonCameraFOV(mount.fov) end
end

local function stopPreview()
  local previous=mount.preview
  if not previous then return end
  mount.preview=nil
  mount.reset()
  if ac.getSim().isReplayActive then
    ac.focusCar(previous.focus)
    ac.setCurrentCamera(previous.mode)
    if previous.mode==ac.CameraMode.Car then ac.setCurrentCarCamera(previous.index)
    elseif previous.mode==ac.CameraMode.Drivable then ac.setCurrentDrivableCamera(previous.drive)
    elseif previous.mode==ac.CameraMode.Free then
      ac.setCameraPosition(previous.pos); ac.setCameraDirection(previous.look,previous.up); ac.setCameraFOV(previous.fov)
    end
  end
end
local function previewCockpit(i)
  stopPreview()
  local sim,car=ac.getSim(),ac.getCar(i)
  if not sim.isReplayActive or not ac.getCar(i) then
    mount.error='Driver unavailable.'; return
  end
  mount.error=nil
  mount.preview={focus=sim.focusedCar,mode=sim.cameraMode,index=sim.carCameraIndex,drive=sim.driveableCameraMode,
    pos=ac.getCameraPosition(),look=ac.getCameraForward(),up=ac.getCameraUp(),fov=ac.getCameraFOV(),
    pass={i,2},driver=ac.getDriverName(i),deadline=ui.time()+2}
  local ok,err=pcall(function()
    ac.focusCar(i); ac.setCurrentCamera(ac.CameraMode.Cockpit)
  end)
  if not ok then stopPreview(); mount.error=tostring(err) end
end
local function updatePreview(sim)
  local preview=mount.preview
  if not preview then return end
  local pass=preview.pass
  local i=pass[1]
  if not sim.isReplayActive or not ac.isWindowOpen('main') or not ac.getCar(i)
      or ac.getDriverName(i)~=preview.driver then stopPreview(); return end
  if sim.focusedCar~=i or sim.cameraMode~=ac.CameraMode.Cockpit then
    if preview.ready or ui.time()>preview.deadline then
      stopPreview(); mount.error='Cockpit camera changed or unavailable.'
    elseif sim.focusedCar==i then
      ac.setCurrentCamera(ac.CameraMode.Cockpit)
    end
    return
  end
  local ok,err=pcall(mount.apply,i,sim)
  if not ok then stopPreview(); mount.error=tostring(err); return end
  preview.ready=true
end
local function passCamera(pass)
  if pass[2]==1 then return ac.CameraMode.Drivable end
  if pass[2]==2 then return ac.CameraMode.Cockpit end
  return ac.CameraMode.Free
end
local function cameraMatches(s,pass)
  return s.focusedCar==pass[1] and s.cameraMode==passCamera(pass)
end
local function selectPassCamera(pass)
  assert(mount.reset(),mount.error)
  ac.focusCar(pass[1]); ac.setCurrentCamera(passCamera(pass))
  if pass[2]==1 then ac.setCurrentDrivableCamera(ac.DrivableCamera.Chase2)
  end
end
local function cameraLabel(pass)
  return pass[2]==1 and 'Native Chase2' or pass[2]==3 and 'Overhead'
    or 'F1 cockpit'
end
local function reportDrivers()
  local drivers={a,b}
  for _,i in ipairs(extraDrivers) do if i>=0 then drivers[#drivers+1]=i end end
  return drivers
end
local function validDrivers(drivers,sim)
  local seen={}
  for _,i in ipairs(drivers) do
    if i<0 or i>=sim.carsCount or seen[i] or not ac.getCar(i) then return false end
    seen[i]=true
  end
  return true
end
local function reportPasses(drivers,includeOverhead)
  -- Retain the original first two drivers' order, then add a pair of views per extra driver.
  local passes={{drivers[1],1},{drivers[2],1},{drivers[1],2},{drivers[2],2}}
  for i=3,#drivers do
    passes[#passes+1]={drivers[i],1}; passes[#passes+1]={drivers[i],2}
  end
  if includeOverhead then passes[#passes+1]={drivers[2],3} end
  return passes
end
local before,after=whole(prefs.secondsBefore,8,2,20),whole(prefs.secondsAfter,6,2,20)
local overhead,confirmed=false,false
local job,pending=nil,false
local picking=false
local hidePanel, fastCapture = true, true
local hudOverride = prefs.hudOverride == true
local tick=0
-- Restore settings backups left by earlier releases.
-- video.ini for the next launch. Never refresh or alter the live models.
local function editVisibilityConfig(original)
  local wanted={HIDE_ARMS=true,HIDE_STEER=true,LOCK_STEER=true}
  local found,section={},false
  local headerCount=0
  local edited=original:gsub('[^\r\n]+',function(line)
    local h=line:match('^%s*%[([^%]]+)%]') or line:match('^\239\187\191%s*%[([^%]]+)%]')
    if h then
      section=h:upper()=='ASSETTOCORSA'
      if section then headerCount=headerCount+1 end
    elseif section then
      local prefix,key=line:match('^(%s*([%w_]+)%s*=%s*)')
      if key and wanted[key:upper()] then
        local k=key:upper(); found[k]=(found[k] or 0)+1
        local value=line:sub(#prefix+1)
        local suffix=value:match('(%s*[;#].*)$') or value:match('(%s*)$') or ''
        return prefix..'0'..suffix
      end
    end
    return line
  end)
  assert(headerCount==1,'Cannot safely identify ASSETTOCORSA section in video.ini')
  local missing={}
  for _,key in ipairs({'HIDE_ARMS','HIDE_STEER','LOCK_STEER'}) do
    assert((found[key] or 0)<=1,'Duplicate video.ini key: '..key)
    if not found[key] then missing[#missing+1]=key..'=0' end
  end
  if #missing>0 then
    local newline=original:find('\r\n',1,true) and '\r\n' or '\n'
    edited=edited:gsub('[^\r\n]+',function(line)
      local h=line:match('^%s*%[([^%]]+)%]') or line:match('^\239\187\191%s*%[([^%]]+)%]')
      if h and h:upper()=='ASSETTOCORSA' then return line..newline..table.concat(missing,newline) end
      return line
    end)
  end
  return edited
end
-- Read just the three managed keys. Never rewrite unrelated settings when recovering
-- an interrupted export after Content Manager or AC has changed video.ini.
local function wheelKeys(text)
  local keys,section,headers={},false,0
  local wanted={HIDE_ARMS=true,HIDE_STEER=true,LOCK_STEER=true}
  for line in text:gmatch('[^\r\n]+') do
    local h=line:match('^%s*%[([^%]]+)%]') or line:match('^\239\187\191%s*%[([^%]]+)%]')
    if h then
      section=h:upper()=='ASSETTOCORSA'
      if section then headers=headers+1 end
    elseif section then
      local prefix,key=line:match('^(%s*([%w_]+)%s*=%s*)')
      key=key and key:upper()
      if key and wanted[key] then
        assert(not keys[key],'Duplicate video.ini key: '..key)
        local rest=line:sub(#prefix+1)
        local suffix=rest:match('(%s*[;#].*)$') or rest:match('(%s*)$') or ''
        keys[key]={line=line,value=rest:sub(1,#rest-#suffix),prefix=prefix,suffix=suffix}
      end
    end
  end
  assert(headers==1,'Cannot safely identify ASSETTOCORSA section in video.ini')
  return keys
end
local function restoredVisibilityConfig(original,edited,current)
  if current==original or current==edited then return original end
  local old=wheelKeys(original)
  local now=wheelKeys(current)
  local section=false
  return (current:gsub('([^\r\n]+)([\r\n]*)',function(line,ending)
    local h=line:match('^%s*%[([^%]]+)%]') or line:match('^\239\187\191%s*%[([^%]]+)%]')
    if h then section=h:upper()=='ASSETTOCORSA'; return line..ending end
    if section then
      local key=line:match('^%s*([%w_]+)%s*=')
      key=key and key:upper()
      local v=key and now[key]
      if v and tonumber(v.value)==0 then
        local o=old[key]
        if o then
          -- Restore original value only while the override is still active.
          if tonumber(o.value)~=0 then return v.prefix..o.value..v.suffix..ending end
        elseif line==key..'=0' then
          -- A missing key was inserted by the override. Remove only its exact line.
          return (ending:gsub('^\r?\n','',1))
        end
      end
    end
    return line..ending
  end))
end
local function recoverVisibilityConfig(path,backup,original,edited)
  local current=io.load(path)
  if current==nil then
    assert(not io.fileExists(path),'Cannot read video.ini; backup retained')
    current=edited
  end
  local restored=restoredVisibilityConfig(original,edited,current)
  if io.load(path)~=restored then
    assert(io.save(path,restored,true) and io.load(path)==restored,'Cannot restore video.ini; backup retained: '..backup)
  end
  io.deleteFile(backup)
  assert(not io.fileExists(backup),'Settings restored but backup could not be removed: '..backup)
end
local cockpit={path=ac.getFolder(ac.FolderID.Cfg)..'/video.ini'}
cockpit.backup=cockpit.path..'.incident-recorder-startup-wheel-backup'
cockpit.legacy=cockpit.path..'.incident-recorder-wheel-backup'

local function hidden(sim)
  return sim.hideSteeringWheel or sim.hideArmsInCockpit or false
end

local function detectCockpit(sim)
  if cockpit.initialized or not sim.isReplayActive or sim.carsCount<1 then return end
  cockpit.initialized=true
  cockpit.restart=hidden(sim)
  cockpit.pending=io.fileExists(cockpit.backup) or io.fileExists(cockpit.legacy)
  cockpit.loaded=cockpit.pending and not cockpit.restart
end

local function restoreFile(backup)
  if not io.fileExists(backup) then return end
  local original=assert(io.load(backup),'Cannot read backup: '..backup)
  recoverVisibilityConfig(cockpit.path,backup,original,editVisibilityConfig(original))
end

local function restoreDriving()
  if not cockpit.pending then return end
  local ok,err=pcall(function()
    -- Older versions could nest a temporary export inside a startup override.
    restoreFile(cockpit.legacy)
    restoreFile(cockpit.backup)
  end)
  if not ok then
    cockpit.error='Restore failed: '..tostring(err)
    pcall(ac.log,'[IncidentRecorder] '..cockpit.error)
    return cockpit.error
  end
  cockpit.loaded=false
  cockpit.pending=false
  cockpit.error=nil
  cockpit.restored=true
  pcall(ac.log,'[IncidentRecorder] Driving settings restored on disk')
end

local function readyForExport(sim)
  detectCockpit(sim)
  return cockpit.initialized and not cockpit.error
end
local function name(i) return tostring(ac.getDriverName(i) or i) end
-- HUD override: only original AC Pedals and Realtime app windows.
-- Window enumeration/accessors are documented in the CSP 0.2.11 SDK.
-- The sim hotkey command identifier is not documented; probe only name-label aliases,
-- stop on the first accepted command and verify actual driverNamesShown before capture.
local function hudKey(value)
  return tostring(value or ''):lower():gsub('[^%w]','')
end
local function hudRole(w)
  local n,t=hudKey(w.name),hudKey(w.title)
  local function matches(v,base)
    return v==base or v==base..'app' or v=='ks'..base or v=='app'..base
  end
  if matches(n,'pedals') or matches(t,'pedals') then return 'pedals' end
  if matches(n,'realtime') or matches(t,'realtime') then return 'realtime' end
end
local function hudWindow(name)
  local a=ac.accessAppWindow(name)
  assert(a and a:valid(),'HUD window unavailable: '..tostring(name))
  return a
end
local function toggleNames(h)
  if h.nameCommand then return ac.trySimKeyPressCommand(h.nameCommand)==true end
  if type(ac.trySimKeyPressCommand)~='function' then return false end
  for _,cmd in ipairs({'Driver Names','Toggle Driver Names','Show Driver Names','Labels','Toggle Labels','Opponent Names','Name Tags'}) do
    local ok,accepted=pcall(ac.trySimKeyPressCommand,cmd)
    if ok and accepted==true then h.nameCommand=cmd; return true end
  end
  return false
end
local function prepareHUD(j)
  local windows=ac.getAppWindows()
  local h={original={},order={},targets={},names=ac.getSim().driverNamesShown,hidden=ac.getUI().appsHidden,deadline=ui.time()+4}
  -- Resolve required windows before touching the layout. Refuse ambiguous matches.
  for _,w in ipairs(windows) do
    local role=hudRole(w)
    if role then
      assert(not h.targets[role] or h.targets[role]==w.name,'Ambiguous HUD app: '..role..' (disable override or rename duplicate app)')
      h.targets[role]=w.name
    end
  end
  assert(h.targets.pedals and h.targets.realtime,'HUD Override: original Pedals and Realtime not found; open them once from AC app sidebar and retry')
  for _,w in ipairs(windows) do
    if not h.original[w.name] then
      local a=hudWindow(w.name)
      h.original[w.name]={visible=a:visible()}
      h.order[#h.order+1]=w.name
    end
  end
  j.hud=h -- From here onward all changes must be restored, even if setup fails.
  if not h.names then
    assert(toggleNames(h),'HUD Override: CSP name command unavailable; press CTRL+L once and retry')
  end
  if h.hidden then ac.setAppsHidden(false) end
  for _,n in ipairs(h.order) do
    local a=hudWindow(n)
    local wanted=n==h.targets.pedals or n==h.targets.realtime
    if a:visible()~=wanted then a:setVisible(wanted) end
  end
end
local function hudReady(j)
  local h=j.hud
  if not h then return true end
  if ac.getUI().appsHidden then return false,'HUD globally hidden (CTRL+H)' end
  if not ac.getSim().driverNamesShown then return false,'Driver names not enabled (CTRL+L)' end
  for _,n in pairs(h.targets) do
    local a=hudWindow(n)
    if not a:visible() then return false,'Required HUD app not visible: '..n end
  end
  -- Check full layout before the first capture and periodically thereafter.
  -- No per-frame enumeration of every app window, to preserve capture performance.
  if not h.nextCheck or ui.time()>=h.nextCheck then
    for _,w in ipairs(ac.getAppWindows()) do
      local a=hudWindow(w.name)
      if not h.original[w.name] then
        h.original[w.name]={visible=a:visible()}; h.order[#h.order+1]=w.name
      end
      if w.name~=h.targets.pedals and w.name~=h.targets.realtime and a:visible() then
        a:setVisible(false); h.nextCheck=nil
        return false,'Hiding extra HUD app: '..w.name
      end
    end
    h.nextCheck=ui.time()+0.5
  end
  return true
end
local function restoreHUD(j)
  local h=j.hud
  if not h then return end
  local errors={}
  local function attempt(fn)
    local ok,err=pcall(fn); if not ok then errors[#errors+1]=tostring(err) end
  end
  for _,n in ipairs(h.order) do
    attempt(function()
      local a=hudWindow(n); local wanted=h.original[n].visible
      if a:visible()~=wanted then a:setVisible(wanted) end
    end)
  end
  attempt(function()
    if ac.getSim().driverNamesShown~=h.names then
      assert(toggleNames(h),'Could not restore driver names; use CTRL+L')
    end
  end)
  attempt(function()
    if ac.getUI().appsHidden~=h.hidden then ac.setAppsHidden(h.hidden) end
  end)
  if #errors>0 then return table.concat(errors,'; ') end
end
local function mergeWarnings(a,b)
  return a and b and (a..'; '..b) or a or b
end
local function restore(j)
  if j.panelHidden then pcall(ac.setWindowOpen,"main",true) end
  ac.focusCar(j.focus); ac.setCurrentCamera(j.mode)
  if ac.getSim().isReplayActive then ac.setReplayPosition(j.originalFrame,0) end
  if j.mode==ac.CameraMode.Free then
    ac.setCameraPosition(j.oldPos); ac.setCameraDirection(j.oldLook,j.oldUp); ac.setCameraFOV(j.oldCameraFov)
  end
  if j.mode==ac.CameraMode.Drivable then ac.setCurrentDrivableCamera(j.drive) end
  if j.mode==ac.CameraMode.Car and j.oldCarCamera~=nil then ac.setCurrentCarCamera(j.oldCarCamera) end
end
-- Real-time mode is intentionally opt-in; the original frame-step writer stays intact.
local endRealtime, updateRealtimeEnd
local function nativeRun(args,timeout,callback,progress)
  assert(type(os.runConsoleProcess)=='function','CSP console process API unavailable')
  -- ASCII-only request avoids Windows/CSP quoting differences and preserves UTF-8 paths.
  local parts={}
  for i,v in ipairs(args) do
    parts[i]=(tostring(v):gsub('.',function(c) return string.format('%02x',c:byte()) end))
  end
  local request='ACIR1_'..table.concat(parts,'_')
  -- Redundant token tolerates launchers that consume the first argument as argv[0].
  return os.runConsoleProcess({filename=helperPath,dataCallback=progress,arguments={request,request},rawArguments=true,workingDirectory=ac.dirname(),timeout=timeout,terminateWithScript=true,separateStderr=true},callback)
end
local function marker(path,value)
  assert(io.save(path,value,true),'Cannot write recorder control file: '..path)
end
-- Track only this capture's files. A worker can briefly retain a Windows file lock.
local cleanup={pending={},ext={'.ready','.go','.started','.stop','.done','.error','.pcm.part','.ready.tmp','.started.tmp','.done.tmp','.error.tmp','.stats','.stats.tmp','.clock','.clockreply','.clockreply.tmp','.sync','.pcm'}}
function cleanup.remove(path)
  if io.fileExists(path) then pcall(io.deleteFile,path) end
  if not io.fileExists(path) then cleanup.pending[path]=nil; return end
  cleanup.pending[path]=cleanup.pending[path] or clock+20
end
function cleanup.retry()
  if not next(cleanup.pending) or clock<(cleanup.nextTry or 0) then return end
  cleanup.nextTry=clock+0.5
  for path,deadline in pairs(cleanup.pending) do
    cleanup.remove(path)
    if cleanup.pending[path] and clock>=deadline then
      cleanup.pending[path]=nil
      report('Could not delete temporary file: '..path)
    end
  end
end
function cleanup.audio(prefix)
  for _,ext in ipairs(cleanup.ext) do cleanup.remove(prefix..ext) end
end
function cleanup.busy(prefix,count)
  for i=1,count do
    for _,ext in ipairs(cleanup.ext) do
      if io.fileExists(prefix..'.'..i..ext) then return true end
    end
  end
  return false
end
function cleanup.run(j)
  closeCapture(j)
  j.cleaned=true
  if j.ownsCapture then cleanup.remove(j.path); j.ownsCapture=false end
  if j.audioPrefix then
    for i=1,#j.passes do cleanup.audio(j.audioPrefix..'.'..i) end
  end
end
local function audioNote(j,msg)
  local line=('[Audio view %d/%d] %s'):format(j.p,#j.passes,tostring(msg))
  pcall(ac.log,'[IncidentRecorder] '..line)
end
local output={progress=0}
local function availableMP4(dir,stem,tag,lfmID)
  local ending=(lfmID and '_'..lfmID or '')..'.mp4'
  for n=1,9999 do
    local filename=stem..tag..(n==1 and '' or '_'..n)..ending
    if not io.fileExists(dir..'/'..filename) then return filename end
  end
end
local function encodeMP4(j,source,partial,suffix)
  local tag=partial and '_partial' or ''
  if j.real and j.audioGood==0 then tag=tag..'_no_audio'
  elseif j.real and j.audioBad>0 then tag=tag..'_audio_incomplete' end
  local filename=availableMP4(j.folder,j.reportName,tag,j.lfmID)
  local target=filename and j.folder..'/'..filename
  local audio=j.real and j.audioGood>0 and j.audioPrefix or '-'
  output.progress=0; output.target=target; output.capture=j
  local detail=''
  local function progress(isError,data)
    if type(data)~='string' then return end
    if isError then detail=(detail..data):sub(-500) end
    for frame in data:gmatch('FRAME (%d+)') do output.progress=math.min(0.99,tonumber(frame)/j.n) end
  end
  local function failed(message)
    muxing=false; lastPath=''; output.capture=nil
    cleanup.run(j)
    report('MP4 failed: '..tostring(message)..suffix)
  end
  if not target then return failed('Could not find a free filename.') end
  muxing=true
  report('Encoding MP4')
  local ok,err=pcall(nativeRun,{'encode',source,target,audio,j.w,j.h,j.fps,j.n,j.count,j.audioDelayMs or 0,quality},1800000,function(e,r)
    if (e and e~='') or type(r)~='table' or r.exitCode~=0 or not io.fileExists(target) then
      return failed((e and e~='' and e) or (detail~='' and detail) or (r and r.stderr) or 'Check Windows Media Foundation availability.')
    end
    muxing=false; output.progress=1; lastPath=target
    output.capture=nil; cleanup.run(j)
    local msg=partial and 'Partial MP4 saved' or 'MP4 saved'
    if j.real and j.audioGood==0 then msg=msg..'  /  no audio'
    elseif j.real and j.audioBad>0 then msg=msg..'  /  incomplete audio' end
    if j.real then msg=msg..'  /  repeated frames: '..j.rtDropped end
    if j.rtDropped>j.n*0.1 and j.fps>30 then msg=msg..'  /  try 30 FPS' end
    if io.fileExists(source) then msg=msg..'  /  frame buffer could not be removed' end
    report(msg..suffix)
  end,progress)
  if not ok then failed(err) end
end
local function finishNow(ok,reason)
  local reverted=mount.reset()
  local j=job; job=nil; pending=false; pcall(restore,j)
  local warning=mergeWarnings(restoreDriving(),restoreHUD(j))
  if not reverted then warning=mergeWarnings(warning,mount.error) end
  local suffix=warning and (' | Settings: '..warning) or ''
  if not ok and (j.stop or j.n==0 or tostring(reason):find('Cancelled',1,true)) then
    cleanup.run(j); report('Stopped: '..tostring(reason)..suffix); return
  end
  if not ok then suffix=' | '..tostring(reason)..suffix end
  local success,path=pcall(sealFrames,j)
  if not success then cleanup.run(j); report('Save failed: '..tostring(path)..suffix); return end
  local launched,err=pcall(encodeMP4,j,path,not ok or reason=='Stopped by user',suffix)
  if not launched then
    muxing=false; output.capture=nil; cleanup.run(j); report('MP4 failed: '..tostring(err)..suffix)
  end
end
local function finish(ok,reason)
  local j=job
  if not j then return end
  if j.real and j.audio then endRealtime(j,ok,reason,false); return end
  finishNow(ok,reason)
end
local function stopAndSave(j)
  if j.n>0 then finish(true,'Stopped by user') else finish(false,'Stopped before any frame was captured') end
end
local reportFilename
local sessionOverride='auto'
local function start()
  stopPreview()
  if not mount.reset() then report(mount.error); return end
  if not io.fileExists(helperPath) or type(os.runConsoleProcess)~='function' then report('ACIRCapture.exe or CSP process support is missing'); return end
  local s=ac.getSim()
  if muxing then report('Wait for the current MP4 export'); return end
  local outFPS=realMode and realFPS or fps
  if choosingFolder or picking then report('Close the file/folder dialog first'); return end
  if not s.isReplayActive then report('BLOCKED: open a replay first'); return end
  if not readyForExport(s) then report('BLOCKED: Check replay data and settings recovery'); return end
  if not hudOverride and not confirmed then report('BLOCKED: tick HUD confirmation'); return end
  if not hudOverride and not s.driverNamesShown then report('BLOCKED: enable driver names (CTRL+L)'); return end
  if math.abs(s.replayPlaybackRate or 0)>0.001 then report('BLOCKED: pause replay first'); return end
  local drivers=reportDrivers()
  if not validDrivers(drivers,s) then report('BLOCKED: select distinct valid drivers'); return end
  if s.replayFrameMs<=0 then report('BLOCKED: replay timing unavailable'); return end
  local passes=reportPasses(drivers,overhead)
  local first=s.replayCurrentFrame-before*1000/s.replayFrameMs
  local count=math.floor((before+after)*outFPS)
  if first<0 or first+(count-1)*1000/outFPS/s.replayFrameMs>=s.replayFrames-1 or (realMode and first+count*1000/outFPS/s.replayFrameMs>=s.replayFrames-1) then report('BLOCKED: not enough replay before/after incident'); return end
  if count*#passes/outFPS>180 then report(string.format('BLOCKED: report exceeds 180 seconds (%.0f s); shorten clip timing or remove drivers/views',count*#passes/outFPS)); return end
  ensureFolder(folder)
  local stem,lfmID=reportFilename(s,drivers[1],drivers[2])
  lastPath=''
  job={reportName=stem,lfmID=lfmID,passes=passes,first=first,step=1000/outFPS/s.replayFrameMs,count=count,p=1,k=0,n=0,fps=outFPS,real=realMode,audioDelayMs=whole(prefs.audioDelayMs,0,-500,500),rtDropped=0,audioGood=0,audioBad=0,originalFrame=s.replayCurrentFrame,focus=s.focusedCar,mode=s.cameraMode,drive=s.driveableCameraMode,phase='seek',folder=folder}
  job.oldCarCamera=s.carCameraIndex
  if job.real then
    local base=folder..'/ACIR_audio_'..os.date('%Y%m%d_%H%M%S')..'_'..math.floor(clock*1000)
    local i=0; job.audioPrefix=base
    while cleanup.busy(job.audioPrefix,#passes) do i=i+1; job.audioPrefix=base..'_'..i end
  end
  job.oldPos=ac.getCameraPosition(); job.oldLook=ac.getCameraForward(); job.oldUp=ac.getCameraUp(); job.oldCameraFov=ac.getCameraFOV()
  if hudOverride then prepareHUD(job) end
  job.fast=fastCapture; job.readyTick=tick+3
  job.started=ui.time()
  if hidePanel or hudOverride then
    job.panelHidden=true
    ac.setWindowOpen('main',false)
  end
  report(job.real and 'Preparing the first view. Keep AC in focus.' or 'Capturing frames. Stop to save a partial clip or press Ctrl+F9 to discard.')
end
-- ACREPLAY v16 direct reader. Reads the file only, not the game replay clock.
-- Layout reference: https://github.com/abchouhan/acreplay-parser (v16 format).
-- Contact geometry is an approximation, not an engine collision event.
-- Some v16 files store one fewer sample per car than in the global stream.
-- Use the global count for scenery only, and require consistent car streams.
local function carFrames(total,previous,frames,wings,index)
  assert(frames>=2 and (frames==total or frames==total-1)
    and (not previous or frames==previous) and wings<=128,
    ('Unsupported car %d: %d samples, header %d, wings %d'):format(index,frames,total,wings))
  return frames
end
local function directScan(q, validate)
  local f=assert(io.open(q.path,'rb')); q.file=f
  local size=assert(f:seek('end')); assert(f:seek('set',0))
  local function read(n) assert(n>=0 and n<=size-(f:seek()),'Truncated replay'); local b=f:read(n); assert(b and #b==n,'Truncated replay'); return b end
  local function uint() return (string.unpack('<I4',read(4))) end
  local function str() local n=uint(); assert(n<=65536,'Invalid string length'); if n==0 then return '' end; return read(n) end
  local function skip(n) assert(n>=0 and n<=size-(f:seek()),'Invalid replay offset'); assert(f:seek('cur',n)) end
  assert(uint()==16,'Unsupported replay version (expected v16)')
  local ms=string.unpack('<d',read(8)); assert(ms>=5 and ms<=1000,'Invalid sample interval')
  local weather,track,layout=str(),str(),str()
  local count,head,n,objects=uint(),uint(),uint(),uint()
  assert(count>=2 and count<=80 and n>=2 and n<=200000 and objects<=10000,'Unsupported replay size')
  assert(head==n,'Circular replay layout not verified')
  q.ms=ms; q.sourceFrames=n; q.track=track; q.layout=layout; q.damageChanges=0
  local match=validate(track,layout,count,n,ms)
  skip((4+12*objects)*n)
  local samples
  local cars={}; local used={}; local abs,sqrt,sin,cos,max=math.abs,math.sqrt,math.sin,math.cos,math.max
  local function half(b,p)
    local a,c=b:byte(p,p+1); local v=a+c*256; local sign=v>=32768 and -1 or 1
    v=v%32768; local e=math.floor(v/1024); local m=v%1024
    if e==31 then return nil end
    if e==0 then return sign*m*2^-24 end
    return sign*(1+m/1024)*2^(e-15)
  end
  for j=1,count do
    local model,driver,nation,team,skin=str(),str(),str(),str(),str()
    local frames,wings=uint(),uint(); samples=carFrames(n,samples,frames,wings,j)
    local id,L,W=match(driver,model,j); assert(id~=nil and not used[id],'Driver mapping is ambiguous: '..driver); used[id]=true
    assert(L and W and L>0.5 and L<8 and W>0.3 and W<3,'Invalid car dimensions')
    local c={id=id,name=driver,L=L,W=W,x={},y={},z={},ux={},uz={},move={},ok={},lap={},gains={}}
    cars[j]=c; skip(20)
    local stride=276+4*wings; local prev={0,0,0,0,0}; local px,py,pz
    local base=1
    while base<=samples do
      local k=math.min(4096,samples-base+1); local final=base+k-1==samples
      local data=read(k*stride-(final and 20 or 0))
      for v=0,k-1 do
        local i=base+v; local p=v*stride+1
        local x,y,z=string.unpack('<fff',data,p); local angle=half(data,p+12)
        local valid=angle~=nil and abs(x)<100000 and abs(y)<100000 and abs(z)<100000
        if not valid then q.invalid=(q.invalid or 0)+1; x,y,z,angle=0,0,0,0 end
        c.x[i],c.y[i],c.z[i]=x,y,z; c.ux[i],c.uz[i]=-sin(angle),cos(angle)
        local d=px and sqrt((x-px)^2+(y-py)^2+(z-pz)^2) or 0
        c.move[i]=d; c.ok[i]=valid and i>1 and d<math.max(3,ms*0.16)
        px,py,pz=x,y,z
        local d1,d2,d3,d4,d5=data:byte(p+239,p+243)
        local gain=max(d1-prev[1],d2-prev[2],d3-prev[3],d4-prev[4],d5-prev[5])
        if i>1 and gain>0 then c.gains[#c.gains+1]={i,gain}; q.damageChanges=q.damageChanges+1 end
        prev[1],prev[2],prev[3],prev[4],prev[5]=d1,d2,d3,d4,d5
        c.lap[i]=data:byte(p+246)+1
      end
      base=base+k; q.frame=math.floor(450*((j-1)+(base-1)/samples)/count); coroutine.yield()
    end
    local extra=uint(); assert(extra<=n*10,'Invalid car trailer'); skip(extra*8)
  end
  assert((q.invalid or 0)<math.max(100,count*samples*0.01),'Too many invalid frames; unsupported replay layout')
  q.parsedOffset=f:seek(); f:close(); q.file=nil
  local events, recent={},{}; local window=math.ceil(2200/ms); local threshold=q.threshold or 1
  local tolerance=q.tolerance or 0.06
  local function damage(c,first,last)
    local best=0
    for _,g in ipairs(c.gains) do
      if g[1]>last then break end
      if g[1]>=first then best=max(best,g[2]) end
    end
    return best
  end
  for j=1,count-1 do
    local a=cars[j]; for k=j+1,count do
      local b=cars[k]; local lastEvent=nil; local broad=(sqrt(a.L*a.L+a.W*a.W)+sqrt(b.L*b.L+b.W*b.W)+tolerance)^2
      for i=2,samples do
        if a.ok[i] and b.ok[i] and (a.move[i]+b.move[i])>ms*0.0007 and abs(a.y[i]-b.y[i])<1.2 then
          local dx,dz=b.x[i]-a.x[i],b.z[i]-a.z[i]
          if dx*dx+dz*dz<=broad then
            local ax,az,bx,bz=a.ux[i],a.uz[i],b.ux[i],b.uz[i]
            local dot,cross=abs(ax*bx+az*bz),abs(ax*bz-az*bx)
            if abs(dx*ax+dz*az)<=a.L+b.L*dot+b.W*cross+tolerance and abs(-dx*az+dz*ax)<=a.W+b.L*cross+b.W*dot+tolerance and abs(dx*bx+dz*bz)<=b.L+a.L*dot+a.W*cross+tolerance and abs(-dx*bz+dz*bx)<=b.W+a.L*cross+a.W*dot+tolerance then
              if lastEvent and (i-1-lastEvent.last)*ms<=1800 then lastEvent.last=i-1
              else
                lastEvent={frame=i-1,last=i-1,a=a.id,b=b.id,kind='Possible light contact',score=0,lap=a.lap[i],_a=a,_b=b}; events[#events+1]=lastEvent
              end
            end
          end
        end
        if i%8192==0 then coroutine.yield() end
      end
      q.pairs=(q.pairs or 0)+1; q.frame=450+math.floor(550*q.pairs/(count*(count-1)/2)); coroutine.yield()
    end
  end
  for _,e in ipairs(events) do
    e.score=max(damage(e._a,e.frame+1-math.ceil(250/ms),e.last+1+window),damage(e._b,e.frame+1-math.ceil(250/ms),e.last+1+window))
    if e.score>=threshold then e.kind='Possible contact + damage' end
    e._a,e._b=nil,nil
  end
  table.sort(events,function(a,b) if a.frame==b.frame then if a.a==b.a then return a.b<b.b end; return a.a<b.a end; return a.frame<b.frame end)
  q.frame=1000; return events
end

-- File-only scanner state. Never changes the replay position until Jump is clicked.
local scan, events, signature = nil, {}, nil
local minDamage, tolerance, filter, selected = 1, 0.06, 0, nil
local autoScan = prefs.autoScan ~= false
local activeKey, activePath, attempted, loadedPath = nil, nil, false, nil
local nextProbe, stableSince = 0, 0
local function replayKey(s)
  local t={ac.getTrackID(),ac.getTrackLayout(),s.replayFrames,s.replayFrameMs,s.carsCount}
  for i=0,s.carsCount-1 do t[#t+1]=name(i); t[#t+1]=ac.getCarID(i) or '' end
  for i,v in ipairs(t) do v=tostring(v); t[i]=#v..':'..v end
  return table.concat(t,'|')
end
local function clearResults()
  events={}; selected=nil; signature=nil; loadedPath=nil; confirmed=false
  extraDrivers={-1,-1,-1}
end
local function stopScan(msg)
  local q=scan; scan=nil
  if q and q.file then pcall(function() q.file:close() end); q.file=nil end
  report(msg)
end
local function normalize(s)
  return tostring(s):gsub('^%s*#%d+%s*|%s*',''):gsub('^%s+',''):gsub('%s+$',''):lower()
end
local function validator(track,layout,count,n,ms)
  local sim=ac.getSim()
  assert(track==ac.getTrackID() and layout==ac.getTrackLayout(),'Selected file track/layout does not match open replay')
  assert(count==sim.carsCount and math.abs(n-sim.replayFrames)<=1 and math.abs(ms-sim.replayFrameMs)<0.1,'Selected file timing/roster does not match open replay')
  local map={}
  for i=0,sim.carsCount-1 do
    local driver=normalize(name(i)); assert(driver~='' and map[driver]==nil,'Duplicate/empty driver name; cannot map safely')
    local c=ac.getCar(i); local model=ac.getCarID(i); local L,W
    if model=='ks_mazda_mx5_cup' then L,W=1.96,0.87
    elseif c and c.aabbSize then L,W=c.aabbSize.z/2,c.aabbSize.x/2 end
    assert(L and W and L>0.5 and L<8 and W>0.3 and W<3,'Invalid car dimensions')
    map[driver]={i,model,L,W}
  end
  return function(driver,model)
    local v=map[normalize(driver)]; assert(v and v[2]==model,'Driver/model does not match open replay: '..driver)
    return v[1],v[3],v[4]
  end
end
local function resolvePath(raw)
  if type(raw)~='string' then return nil end
  raw=raw:gsub('^%s+',''):gsub('%s+$',''):gsub('^"(.*)"$','%1'):gsub('\\','/')
  if raw=='' then return nil end
  local path=(raw:match('^%a:/') or raw:sub(1,1)=='/') and raw or replayFolder..'/'..raw
  if io.fileExists(path) then return path end
  if not path:lower():match('%.acreplay$') and io.fileExists(path..'.acreplay') then return path..'.acreplay' end
end
local function currentReplayPath(s)
  if not s.isReplayActive then return nil end
  -- Added in CSP 0.3.0; older CSP uses the launch configuration instead.
  if type(ac.getReplayFilename)=='function' then
    local ok,raw=pcall(ac.getReplayFilename)
    if ok then local path=resolvePath(raw); if path then return path end end
  end
  if not s.isReplayOnlyMode then return nil end -- never use stale launch config for instant replay
  local ok,raw=pcall(function()
    local cfg=ac.INIConfig.raceConfig()
    if cfg:get('REPLAY','ACTIVE',0)==1 then return cfg:get('REPLAY','FILENAME','') end
  end)
  if ok then return resolvePath(raw) end
end
-- Validate header and roster without loading frame data, also on cache hits.
-- Include dimensions and file attributes in cache identity; never execute cache content.
local function inspectReplay(path,key,threshold,margin,reporter,frame)
  local f=assert(io.open(path,'rb'))
  local ok,result=pcall(function()
    local attrs=io.getAttributes(path)
    local size=assert(f:seek('end')); assert(f:seek('set',0))
    local function read(n) assert(n>=0 and n<=size-f:seek(),'Truncated replay'); local b=f:read(n); assert(b and #b==n,'Truncated replay'); return b end
    local function uint() return (string.unpack('<I4',read(4))) end
    local function str() local n=uint(); assert(n<=65536,'Invalid string'); return read(n) end
    local function skip(n) assert(n>=0 and n<=size-f:seek(),'Invalid offset'); assert(f:seek('cur',n)) end
    assert(uint()==16,'Unsupported replay version (expected v16)')
    local ms=string.unpack('<d',read(8)); assert(ms>=5 and ms<=1000,'Invalid sample interval')
    local weather,track,layout=str(),str(),str()
    local count,head,n,objects=uint(),uint(),uint(),uint()
    assert(count>=2 and count<=80 and n>=2 and n<=200000 and objects<=10000 and head==n,'Unsupported replay layout')
    local match=validator(track,layout,count,n,ms)
    local parts={'ACIR-cache-v1',key,tostring(size),tostring(attrs.lastWriteTime),tostring(threshold),string.format('%.9f',margin)}
    skip((4+12*objects)*n)
    local used,completed,samples={},nil,nil
    for j=1,count do
      local model,driver,nation,team,skin=str(),str(),str(),str(),str()
      local frames,wings=uint(),uint(); samples=carFrames(n,samples,frames,wings,j)
      local id,L,W=match(driver,model); assert(not used[id],'Driver mapping is ambiguous'); used[id]=true
      parts[#parts+1]=string.format('%d:%.9f:%.9f',id,L,W)
      -- Sample the start, middle and end of each car block to catch common file replacements.
      local block=samples*(276+4*wings); local pos=f:seek()
      if id==reporter then
        -- Same v16 field as directScan: 20-byte prefix, zero-based frame, byte 246.
        assert(frame>=0 and frame<samples,'Incident outside car timeline')
        assert(f:seek('set',pos+20+frame*(276+4*wings)+246))
        completed=read(1):byte()
      elseif reporter==nil then
        for _,off in ipairs({0,math.floor(block/2),block-32}) do
          assert(f:seek('set',pos+off)); parts[#parts+1]=read(32)
        end
      end
      assert(f:seek('set',pos+block)); local extra=uint(); assert(extra<=n*10,'Invalid car trailer'); skip(extra*8)
    end
    if reporter~=nil then return assert(completed,'Reporting driver missing') end
    return (table.concat(parts,'|'):gsub('.',function(c) return string.format('%02x',c:byte()) end))
  end)
  f:close(); assert(ok,result); return result
end
local function cacheIdentity(path,key,threshold,margin)
  return inspectReplay(path,key,threshold,margin)
end
local function completedLaps(path,reporter,frame)
  return inspectReplay(path,'',0,0,reporter,frame)
end
local function sessionFor(s,path)
  if sessionOverride~='auto' then return sessionOverride end
  local file=(path or ''):lower():match('[^/\\]+$') or ''
  local code=file:match('^ac_%d+%-%d+_([qr])_')
  if code then return code=='q' and 'quali' or 'race' end
  if file:find('%f[%a]quali%f[%A]') or file:find('%f[%a]qualifying%f[%A]') then return 'quali' end
  if file:find('%f[%a]race%f[%A]') then return 'race' end
  if s.raceSessionType==ac.SessionType.Qualify then return 'quali' end
  if s.raceSessionType==ac.SessionType.Race then return 'race' end
end
local function safePart(t)
  local v=t:gsub('[%c<>:"/\\|?*%s_]+','-'):gsub('^[%.%-]+',''):gsub('[%.%-]+$','')
  if #v>40 then
    local cut=41
    while cut>1 and v:byte(cut)>=128 and v:byte(cut)<192 do cut=cut-1 end
    v=v:sub(1,cut-1)
  end
  return v~='' and v or 'unknown'
end
local function surname(id)
  local n=name(id):gsub('^%s*#%d+%s*|%s*',''):gsub('%s*%b[]%s*$',''):gsub('%s*%b()%s*$',''):gsub('%s*#%d+%s*$','')
  return safePart(n:match('(%S+)%s*$') or tostring(id))
end
-- CSP v1 stores a 32-bit extension offset after its footer signature.
-- Only inspect the start of the extension, never the frame stream or skin names.
local function replayLFMID(path)
  if not path then return nil end
  local f=io.open(path,'rb')
  if not f then return nil end
  local ok,id=pcall(function()
    local size=f:seek('end',0)
    if not size or size<31 or not f:seek('set',size-31) then return end
    local footer=f:read(31)
    if not footer or footer:sub(1,23)~='__AC_SHADERS_PATCH_v1__' then return end
    local a,b,c,d=footer:byte(24,27)
    local offset=a+b*256+c*65536+d*16777216
    if offset>=size-31 or not f:seek('set',offset) then return end
    local data=f:read(math.min(262144,size-31-offset))
    local remote=data and data:match('%[REMOTE%][ \t]*\r?\n([^%[]*)')
    if not remote then return end
    for line in remote:gmatch('[^\r\n]+') do
      local value=line:match('^%s*SERVER_NAME%s*=%s*(.*)$')
      if value then
        local id=value:lower():match([[^%s*['"]?%s*lowfuelmotorsport%.com%s*|%s*(%d+)%s*|%s*%d+%s*['"]?%s*$]])
        if id and #id<=16 and not id:match('^0+$') then return id end
        return
      end
    end
  end)
  f:close()
  if ok then return id end
end
reportFilename=function(s,reporter,reported)
  local path=currentReplayPath(s)
  if not path and loadedPath and signature==replayKey(s) then path=loadedPath end
  local session=assert(sessionFor(s,path),'Select Race or Qualifying in Drivers')
  local lap=0
  if session=='race' then
    local ok,completed=false,nil
    if path then ok,completed=pcall(completedLaps,path,reporter,math.floor(s.replayCurrentFrame)) end
    if not ok then
      pcall(ac.log,'[IncidentRecorder] Using reporting car lapCount: '..tostring(completed))
      completed=ac.getCar(reporter).lapCount
    end
    assert(type(completed)=='number' and completed>=0,'Reporting driver lap unavailable')
    lap=completed+1
  end
  local track=ac.getTrackID():lower():gsub('^ks_',''):gsub('^rt_','')
  local model=ac.getCarID(reporter):lower():gsub('^ks_','')
  if model:find('mx5',1,true) or model:find('mx%-5') then model='mx5' end
  return table.concat({surname(reporter),'vs',surname(reported),session,'lap'..lap,safePart(track),safePart(model)},'_'),replayLFMID(path)
end
-- Content Manager can index any file beside a replay. Keep the incident
-- lists in the app directory. The full identity is still verified on read.
local cacheFolder=ac.dirname()..'/cache'
local function cachePath(path)
  local key=path:gsub('\\','/'):lower()
  local hash=5381
  for i=1,#key do hash=(hash*33+key:byte(i))%4294967296 end
  return cacheFolder..'/'..string.format('%08x',hash)..'.acir-cache'
end
local function loadCache(q,sim)
  local path=cachePath(q.path)
  if not io.fileExists(path) or io.fileSize(path)>4*1024*1024 then return nil end
  local data=io.load(path); if type(data)~='string' then return nil end
  local header,body=data:match('^([^\n]*)\n(.*)$'); if header~=q.identity then return nil end
  local total,rest=body:match('^(%d+)\n(.*)$'); total=tonumber(total); if not total or total>100000 then return nil end
  local out={}
  for line in rest:gmatch('[^\n]+') do
    local f,l,a,b,lap,score=line:match('^(%d+),(%d+),(%d+),(%d+),(%d+),(%d+)$')
    f,l,a,b,lap,score=tonumber(f),tonumber(l),tonumber(a),tonumber(b),tonumber(lap),tonumber(score)
    if not f or f>=sim.replayFrames or l<f or l>=sim.replayFrames or a>=sim.carsCount or b>=sim.carsCount or a==b or lap<1 or lap>256 or score>255 then return nil end
    if #out>0 and f<out[#out].frame then return nil end
    out[#out+1]={frame=f,last=l,a=a,b=b,lap=lap,score=score,kind=score>=q.threshold and 'Possible contact + damage' or 'Possible light contact'}
  end
  if #out~=total then return nil end
  return out
end
local function saveCache(q,list)
  -- Avoid caching a replay which changed while it was being read.
  if cacheIdentity(q.path,q.key,q.threshold,q.tolerance)~=q.identity then return false end
  local rows={q.identity,tostring(#list)}
  for _,e in ipairs(list) do rows[#rows+1]=string.format('%d,%d,%d,%d,%d,%d',e.frame,e.last,e.a,e.b,e.lap,e.score) end
  ensureFolder(cacheFolder)
  return io.save(cachePath(q.path),table.concat(rows,'\n')..'\n',true)
end
local function startScan(path,key,force)
  clearResults()
  local q={path=path,frame=0,last=1000,threshold=minDamage,tolerance=tolerance,key=key}
  local ok,identity=pcall(cacheIdentity,path,key,q.threshold,q.tolerance)
  -- Cache is optional: if its preflight fails, retain the original direct reader
  -- (which independently validates track, timing and every driver/model).
  q.identity=ok and identity or nil
  if q.identity and not force then
    local success,cached=pcall(loadCache,q,ac.getSim())
    if success and cached then
      events=cached; signature=key; loadedPath=path
      report('Loaded saved incident list: '..#events..' possible contacts'); return
    end
  end
  q.co=coroutine.create(function() return directScan(q,validator) end)
  scan=q; report('Reading replay file directly (no playback)')
end
local function beginScan()
  local s=ac.getSim()
  if not s.isReplayActive then report('Open the matching saved replay first'); return end
  if picking or choosingFolder or scan or job then return end
  attempted=true
  local key=replayKey(s); picking=true
  local ok,err=pcall(os.openFileDialog,{title='Select the same replay that is open in AC',defaultFolder=replayFolder,folder=replayFolder,fileTypes={{name='AC replay',mask='*.acreplay'}},addAllFilesFileType=false},function(e,path)
    picking=false
    if e then report('Replay selection: '..tostring(e)); return end
    if not path or path=='' then return end
    local current=ac.getSim()
    if job or scan or not current.isReplayActive or replayKey(current)~=key then report('Replay changed; open it again'); return end
    activeKey=key; activePath=currentReplayPath(current); attempted=true
    startScan(path,key,true)
  end)
  if not ok then picking=false; report(tostring(err)) end
end
local function scanUpdate()
  local q=scan; local s=ac.getSim()
  if not s.isReplayActive or replayKey(s)~=q.key then stopScan('Scan cancelled: replay changed'); clearResults(); return end
  local start=os.clock()
  for i=1,24 do
    local ok,res=coroutine.resume(q.co)
    if not ok then stopScan('Direct scan failed: '..tostring(res)); return end
    if coroutine.status(q.co)=='dead' then
      events=res; signature=q.key; loadedPath=q.path
      local saved,result=false,false
      if q.identity then saved,result=pcall(saveCache,q,events) end
      stopScan('Scan complete: '..#events..' possible contacts'..((saved and result) and ' | list saved' or ' | cache not saved')); return
    end
    if os.clock()-start>0.008 then break end
  end
end
local function autoUpdate(s)
  if not s.isReplayActive then
    if scan then stopScan('Scan cancelled: replay closed') end
    if activeKey or signature then clearResults() end
    sessionOverride="auto"
    activeKey=nil; activePath=nil; attempted=false; nextProbe=0; return
  end
  if clock<nextProbe then return end
  nextProbe=clock+0.5
  if s.replayFrames<2 or s.replayFrameMs<=0 or s.carsCount<2 then return end
  local key=replayKey(s); local path=currentReplayPath(s)
  if key~=activeKey or path~=activePath then
    if scan then stopScan('Scan cancelled: replay changed') end
    sessionOverride="auto"
    clearResults(); activeKey=key; activePath=path; attempted=false; stableSince=clock
  end
  if not autoScan or attempted or scan or picking or choosingFolder or clock-stableSince<0.7 then return end
  if not path then
    if clock-stableSince>=4 then attempted=true; report('Replay filename unavailable. Choose replay in Incidents.') end
    return
  end
  attempted=true; startScan(path,key,false)
end
local function jump(e,pre)
  local s=ac.getSim(); if not s.isReplayActive or replayKey(s)~=signature or math.abs(s.replayPlaybackRate or 0)>0.001 then report('Pause matching replay first'); return end
  if currentReplayPath(s)~=activePath then clearResults(); report('Replay changed; reload incidents'); return end
  if e~=events[selected or 0] then
    extraDrivers={-1,-1,-1}
    confirmed=false
  end
  -- The selected contact supplies only its two participants. Extras are manual.
  if pre==0 or e~=events[selected or 0] then
    a=e.a; b=e.b
    for i=1,3 do
      if extraDrivers[i]==a or extraDrivers[i]==b then extraDrivers[i]=-1 end
    end
  end
  ac.focusCar(a); ac.setReplayPosition(math.min(s.replayFrames-1,math.max(0,e.frame-math.floor(pre*1000/s.replayFrameMs))),0)
  report(pre>0 and 'Preview before incident' or 'Incident selected; verify HUD before export')
  return true
end
-- Recorder menu and capture control presentation.
local palette={text=rgbm(0.94,0.97,1,1), muted=rgbm(0.69,0.75,0.82,1),
  accent=rgbm(0.30,0.86,0.80,1), damage=rgbm(1,0.64,0.31,1),
  light=rgbm(0.43,0.82,0.92,1), good=rgbm(0.44,0.84,0.63,1)}
local function section(title)
  ui.dummy(vec2(0,4)); ui.pushFont(ui.Font.Small)
  ui.textColored(title,palette.accent); ui.popFont(); ui.separator()
end
local function hint(text)
  ui.pushStyleColor(ui.StyleColor.Text,palette.muted); ui.textWrapped(text); ui.popStyleColor()
end
local function wideButton(label,primary,height)
  if primary then
    ui.pushStyleColor(ui.StyleColor.Button,rgbm(0.025,0.39,0.38,1))
    ui.pushStyleColor(ui.StyleColor.ButtonHovered,rgbm(0.03,0.49,0.46,1))
    ui.pushStyleColor(ui.StyleColor.ButtonActive,rgbm(0.02,0.29,0.29,1))
  end
  local pressed=ui.button(label,vec2(math.max(1,ui.availableSpaceX()),height or 30))
  if primary then ui.popStyleColor(3) end
  return pressed
end
-- Floating control is not an AC app window, so HUD Override cannot hide it.
-- Screenshots include all HUD: draw only between capture requests, and pause
-- while the user is interacting. No additional frame wait if the regular seek
-- settling frame already rendered without the control.
local stopW,stopH=218,82
local stopX,stopY=tonumber(prefs.stopPanelX) or -1,tonumber(prefs.stopPanelY) or 24
local stopOverlayAvailable=false
local function stopPosition(u)
  local x=stopX<0 and u.windowSize.x-stopW-24 or stopX
  return math.max(0,math.min(x,u.windowSize.x-stopW)),math.max(0,math.min(stopY,u.windowSize.y-stopH))
end
local function stopNear(j,u)
  if not stopOverlayAvailable then return false end
  local x,y=stopPosition(u); local m=u.mousePos
  return (j.stopDragging and u.isMouseLeftKeyDown) or
    (m.x>=x-10 and m.x<=x+stopW+10 and m.y>=y-10 and m.y<=y+stopH+10)
end
local function drawStopOverlay(mode)
  local j=job
  if not j then return end
  if mode~='replay' and mode~='game' then j.stopOverlayVisible=false; return end
  local u=ac.getUI()
  if not u.isMouseLeftKeyDown and j.stopDragging then
    j.stopDragging=false; prefs.stopPanelX=stopX; prefs.stopPanelY=stopY
  end
  if pending or j.stop or j.stopAndSave or (j.phase~='seek' and not stopNear(j,u)) then
    j.stopOverlayVisible=false; return
  end
  local x,y=stopPosition(u)
  j.stopOverlayVisible=true
  ui.toolWindow('ACIR_StopRecording',vec2(x,y),vec2(stopW,stopH),false,true,function()
    local total=j.count*#j.passes
    local percent=math.floor(100*j.n/math.max(1,total))
    ui.button('Drag to move   /   '..percent..'%###ACIRdrag',vec2(math.max(1,ui.availableSpaceX()),22))
    if ui.itemActive() and u.isMouseLeftKeyDown then
      local d=ui.mouseDelta()
      j.stopDragging=true
      stopX=math.max(0,math.min(x+d.x,u.windowSize.x-stopW))
      stopY=math.max(0,math.min(y+d.y,u.windowSize.y-stopH))
    end
    if wideButton('STOP & SAVE',true,34) then j.stopAndSave=true end
  end)
  -- Returning nil preserves the regular AC HUD and all other UI.
end
local function replayTime(frame,sim)
  local cs=math.max(0,math.floor(frame*sim.replayFrameMs/10+0.5))
  return string.format('%02d:%02d.%02d',math.floor(cs/6000),math.floor(cs/100)%60,cs%100)
end
local function scannerUI(sim)
  if not sim.isReplayActive then hint('Open a saved replay to load incidents. No live detection.'); return end
  if signature and replayKey(sim)~=signature then clearResults() end
  section('REPLAY SOURCE')
  if loadedPath then
    ui.textWrapped(loadedPath:match('[^/\\]+$') or loadedPath)
    if ui.itemHovered() then ui.setTooltip(loadedPath) end
  else hint(activePath and 'Replay detected. Waiting for incident list.' or 'Replay file not detected. Select the matching file below.') end
  if ui.checkbox('Scan automatically when a replay opens',autoScan) then
    autoScan=not autoScan; prefs.autoScan=autoScan; attempted=false
  end
  local w=math.max(1,(ui.availableSpaceX()-8)/2)
  if activePath or loadedPath then
    if ui.button('Rescan',vec2(w,30)) and not picking and not choosingFolder then attempted=true; startScan(loadedPath or activePath,replayKey(sim),true); return end
    ui.sameLine(0,8)
  end
  if wideButton('Choose replay') then beginScan(); return end
  ui.treeNode('Scan sensitivity',function()
    hint('Replay folder: '..replayFolder)
    minDamage=ui.slider('Damage threshold',minDamage,1,20,'%.0f',true)
    minDamage=math.floor(minDamage+0.5)
    tolerance=ui.slider('Contact tolerance (m)',tolerance,0,0.25,'%.2f',1)
    hint('Higher tolerance includes wider gaps. The damage threshold marks stronger impacts. Rescan to apply changes. Pit lane contacts are included.')
  end)
  section('POSSIBLE CONTACTS')
  local damage,visible=0,0
  local function matches(e)
    local own=e.a==0 or e.b==0
    return filter==0 or filter==1 and own or filter==2 and not own or filter==3 and (e.a==a or e.b==a)
  end
  for _,e in ipairs(events) do if e.score>=minDamage then damage=damage+1 end end
  ui.pushFont(ui.Font.Title); ui.text(tostring(#events)..' possible contacts'); ui.popFont()
  ui.textColored(tostring(damage)..' with damage',palette.damage); ui.sameLine(); ui.textColored(tostring(#events-damage)..' light',palette.light)
  ui.setNextItemWidth(math.max(1,ui.availableSpaceX()-70))
  ui.combo('Filter',({'All incidents','My incidents','Other drivers','Reporting driver'})[filter+1],0,function()
    for i,v in ipairs({'All incidents','My incidents','Other drivers','Reporting driver'}) do if ui.selectable(v,filter==i-1) then filter=i-1 end end
  end)
  if filter==3 then hint('Filtering by reporting driver: '..name(a)) end
  for _,e in ipairs(events) do if matches(e) then visible=visible+1 end end
  hint(string.format('%d of %d shown  |  Time / Lap / Drivers',visible,#events))
  hint('Pause playback and select a contact to set the drivers and capture point.')
  local clicked
  ui.childWindow('IncidentList',vec2(0,252),true,0,function()
    if visible==0 then hint(signature and 'No matching contacts.' or 'No incident list loaded yet.') end
    for i,e in ipairs(events) do
      if matches(e) then
        local hasDamage=e.score>=minDamage
        local label=string.format('%s   |   LAP %d   |   %s',replayTime(e.frame,sim),e.lap,hasDamage and ('DAMAGE +'..e.score) or 'LIGHT')
        ui.pushStyleColor(ui.StyleColor.Text,hasDamage and palette.damage or palette.light)
        if ui.selectable(label..'##incident'..i,selected==i,0,vec2(0,24)) then clicked=i end
        ui.popStyleColor()
        local pair=name(e.a)..' / '..(e.b>=0 and name(e.b) or '-')
        if ui.selectable(pair..'##pair'..i,selected==i,0,vec2(0,24)) then clicked=i end
        if ui.itemHovered() then ui.setTooltip(pair) end
        ui.separator()
      end
    end
  end)
  -- Apply after drawing the list: jump also changes report drivers, which
  -- can affect the Reporting driver filter. Both lines of an entry are clickable.
  if clicked and jump(events[clicked],0) then selected=clicked end
  local e=events[selected or 0]
  if e then
    section('SELECTED INCIDENT')
    ui.textColored(replayTime(e.frame,sim)..'  |  LAP '..e.lap,palette.accent)
    ui.textWrapped(name(e.a)..' / '..(e.b>=0 and name(e.b) or '-'))
    hint(e.score>=minDamage and ('Possible contact + nearby damage ('..e.score..')') or 'Possible light contact; verify in replay.')
    if wideButton('Preview from 8 seconds earlier',false,32) then jump(e,8) end
    hint('Select the contact again after previewing to return to the exact frame.')
  else hint('Check the driver order in Drivers before recording.') end
end
-- Windows process-loopback worker: one separate PCM stream for each camera pass.
-- The helper waits for .go, toggles native replay playback, and timestamps PCM with QPC.
-- Video follows actual playback at 1x; skipped screenshot slots repeat the previous JPEG,
-- rather than speeding the movie up or allowing accumulated A/V drift.
local function audioError(a)
  if io.fileExists(a.prefix..'.error') then return io.load(a.prefix..'.error') or 'WASAPI capture failed' end
  if a.exited and not io.fileExists(a.prefix..'.done') then return a.exitWhy and a.exitWhy~='' and a.exitWhy or 'Audio helper exited unexpectedly' end
end
-- Prefer AC's internal command when available; the command name is not guaranteed by CSP.
-- Otherwise use the user's actual Pause Replay binding, not a hard-coded Ctrl+Space.
local function replayCommand(j)
  if type(ac.trySimKeyPressCommand)~='function' then return false end
  local commands=j.replayCommand and {j.replayCommand} or {'Pause Replay','PAUSE_REPLAY','Pause replay'}
  for _,cmd in ipairs(commands) do
    local ok,accepted=pcall(ac.trySimKeyPressCommand,cmd)
    if ok and accepted==true then j.replayCommand=cmd; return true end
  end
  return false
end
local function startAudio(j)
  if j.replayKey==nil then
    local ok,value=pcall(function() return ac.INIConfig.controlsConfig():get('PAUSE_REPLAY','KEY','0x20') end)
    j.replayKey=ok and (tonumber(value) or -1) or 32
  end
  local a={prefix=j.audioPrefix..'.'..j.p,deadline=ui.time()+15,shots=0,latencySum=0,latencyMax=0,repeated=0,used=0,serial=0}
  j.audio=a; j.phase='rt_ready'
  local pass=j.passes[j.p]
  audioNote(j,'Camera: '..cameraLabel(pass))
  audioNote(j,'Starting worker: '..a.prefix..' | pause key='..j.replayKey)
  nativeRun({'capture',a.prefix,tostring(j.count/j.fps),tostring(j.replayKey)},math.floor((j.count/j.fps+45)*1000),function(e,data)
    a.exited=true
    if j.cleaned then cleanup.audio(a.prefix); return end
    a.exitWhy=(e and e~='' and e) or nil
    if type(data)=='table' and data.exitCode~=0 then a.exitWhy=a.exitWhy or (data.stderr and data.stderr~='' and data.stderr) or ('exit code '..tostring(data.exitCode)) end
    if job==j and j.audio==a then audioNote(j,'Worker exit: '..tostring(a.exitWhy or 'OK')..' | '..(type(data)=='table' and tostring(data.stdout or '') or '')) end
  end)
end
-- A monotonic clock independent of replay speed and UI frame delta.
local function syncClock() return os.preciseClock() end
local function nativeStop(j)
  local a=j.audio
  if not a or a.stopSent then return end
  local s=ac.getSim(); local rate=s.replayPlaybackRate or 0
  if a.clockRef and a.syncStart and a.syncLastTime and a.syncLastReplay then
    local payload=string.format('%s %.9f %.9f %.9f',a.clockRef,a.syncStart-a.clockMid,a.syncLastTime-a.clockMid,a.syncLastReplay)
    local ok,e=pcall(marker,a.prefix..'.sync',payload)
    if not ok then audioNote(j,'Sync marker failed: '..tostring(e)) end
    audioNote(j,string.format('Replay sync: %.3fs wall / %.3fs replay | clock round trip %.1fms',a.syncLastTime-a.syncStart,a.syncLastReplay,(a.clockRTT or 0)*1000))
  end
  local mode='nopause'
  if s.isReplayActive and math.abs(rate)>0.001 then
    if a.direct and replayCommand(j) then mode='nopause' else mode='pause' end
  elseif s.isReplayActive and a.go and not a.playSeen and not a.direct and not io.fileExists(a.prefix..'.started') then
    mode='cancel'
  end
  audioNote(j,'Stop request: '..mode..' rate='..tostring(rate)..' frame='..tostring(s.replayCurrentFrame))
  local ok,e=pcall(marker,a.prefix..'.stop',mode)
  a.stopSent=true; a.stopAt=ui.time(); if not ok then a.stopError=tostring(e) end
end
endRealtime=function(j,ok,reason,advance)
  if j.rtEnd then
    if not ok then j.rtEnd.ok=false; j.rtEnd.reason=reason; j.rtEnd.advance=false end
    return
  end
  j.rtEnd={ok=ok,reason=reason,advance=advance,at=ui.time()}
  nativeStop(j)
end
-- Each real screenshot is tagged with the observed replay time at request.
-- Assign to the nearest CFR slot, never shift an old screenshot forward just
-- because that slot has already been written. Fill gaps with the nearest real
-- image on either side (no generated or interpolated evidence).
local function writeRT(j,data,stamp)
  local a=j.audio
  stamp=math.max(0,stamp)
  local slot=math.min(j.count-1,math.floor(stamp*j.fps+0.5))
  local prev=a.lastSample
  a.serial=a.serial+1
  local sample={data=data,time=stamp,id=a.serial}
  while j.k<=slot and j.k<j.count do
    local target=j.k/j.fps
    local chosen=sample
    if prev and math.abs(target-prev.time)<=math.abs(target-stamp) then chosen=prev end
    appendFrame(j,chosen.data); j.k=j.k+1
    if a.lastWrittenID==chosen.id then
      j.rtDropped=j.rtDropped+1; a.repeated=a.repeated+1
    else a.used=a.used+1 end
    a.lastWrittenID=chosen.id
  end
  a.lastSample=sample; j.lastJPEG=data
end
local function rtScreenshot(j,stamp,initial)
  local a=j.audio; pending=true; j.request=ui.time()
  local requested=syncClock()
  local ok,e=pcall(ac.makeSimpleScreenshot,ac.ScreenshotFormat.JPG,function(err,data)
    if job~=j or j.audio~=a then return end
    pending=false
    if j.rtEnd and (not j.rtEnd.ok or not j.rtEnd.advance) then return end
    if err or type(data)~='string' then finish(false,'Real-time screenshot failed: '..tostring(err)); return end
    local success,why=pcall(function()
      if initial then j.lastJPEG=data; a.initial=true else
        local latency=math.max(0,syncClock()-requested)
        a.shots=a.shots+1; a.latencySum=a.latencySum+latency; a.latencyMax=math.max(a.latencyMax,latency)
        writeRT(j,data,stamp)
      end
    end)
    if not success then finish(false,why) end
  end)
  if not ok then pending=false; finish(false,e) end
end
updateRealtimeEnd=function(j,s)
  local r,a=j.rtEnd,j.audio
  if not a then finishNow(r.ok,r.reason); return end
  if pending and ui.time()-j.request<3 then return end
  if pending then pending=false; r.ok=false; r.advance=false; r.reason='Screenshot timeout during stop' end
  local done=io.fileExists(a.prefix..'.done'); local why=audioError(a)
  if a.stopError then why=a.stopError end
  -- During initial preparation no audio is needed if saving earlier complete views.
  local empty=j.k==0 and not r.advance
  if not done and not why and not a.exited and ui.time()-r.at<10 then return end
  if not done and not why then why='Audio worker did not stop in time' end
  -- An audio worker failure after playback started must not discard the video
  -- or prevent recording the next camera. Pause/recovery still must succeed.
  if not empty and why and not a.endNoted then audioNote(j,'Worker problem: '..tostring(why)); a.endNoted=true end
  -- Replay is always paused before a camera/seek change. If the worker failed
  -- after starting playback, make one foreground-only recovery attempt.
  if s.isReplayActive and math.abs(s.replayPlaybackRate or 0)>0.001 then
    if not a.recoveryAt then
      a.recoveryAt=ui.time()
      if not replayCommand(j) then pcall(nativeRun,{'pause',tostring(j.replayKey)},3000,function(e,data) if job==j then audioNote(j,'Pause recovery: '..tostring(e or '')..' exit='..tostring(type(data)=='table' and data.exitCode or '?')) end end) end
      return
    end
    if ui.time()-a.recoveryAt<2 then return end
    r.ok=false; r.advance=false; r.reason='Replay did not pause; use your Pause Replay binding. Rate='..tostring(s.replayPlaybackRate)..' frame='..tostring(s.replayCurrentFrame)..'. '..tostring(r.reason or '')
  end
  if r.ok and r.advance then
    if not j.lastJPEG or j.k<2 then
      r.ok=false; r.reason='No usable video frames in this view'
    else
      local ok,e=pcall(function()
        if j.count-j.k>math.max(2,math.floor(j.fps*0.25)) then audioNote(j,'Video tail repeated: '..(j.count-j.k)..' frames') end
        while j.k<j.count do
          appendFrame(j,j.lastJPEG); j.k=j.k+1
          if a.lastSample and a.lastWrittenID~=a.lastSample.id then
            a.used=a.used+1; a.lastWrittenID=a.lastSample.id
          else j.rtDropped=j.rtDropped+1; a.repeated=a.repeated+1 end
        end
      end)
      if not ok then r.ok=false; r.reason=e end
    end
  end
  do
    local stats=io.fileExists(a.prefix..'.stats') and io.load(a.prefix..'.stats') or ''
    local peak=tonumber(tostring(stats):match(' peak=(%d+)')) or 0
    local usable=done and not why and io.fileExists(a.prefix..'.pcm') and peak>8
    local samples=tonumber(tostring(stats):match(' writtenBeforePad=(%d+)')) or 0
    local short=samples<math.max(0,math.floor(j.k*44100/j.fps)-11025)
    if j.k>0 then
      if usable then j.audioGood=j.audioGood+1 end
      if not usable or short then j.audioBad=j.audioBad+1 end
    end
    audioNote(j,string.format('Video timing: actualScreenshots=%d usedImages=%d repeatedSlots=%d avgCallbackMs=%.1f maxCallbackMs=%.1f audioDelayMs=%d',a.shots,a.used,a.repeated,a.latencySum*1000/math.max(1,a.shots),a.latencyMax*1000,j.audioDelayMs or 0))
    audioNote(j,'Video frames='..j.k..'/'..j.count..' | '..(stats~='' and stats or 'No PCM statistics')..(why and (' | error='..tostring(why)) or ''))
  end
  j.audio=nil; j.rtEnd=nil; j.lastJPEG=nil
  if r.ok and r.advance then
    j.p=j.p+1; j.k=0; j.phase='seek'; j.rtT0=nil; j.stopHover=false
    if j.p>#j.passes then finishNow(true) end
  else
    finishNow(r.ok,r.reason)
  end
end
local function realCamera(j,pass)
  if pass[2]==3 then
    local ca,cb=ac.getCar(a),ac.getCar(b)
    local center=(ca.position+cb.position)*0.5
    local pos=center+vec3(0,math.max(15,(ca.position-cb.position):length()),0)-ca.look*5
    ac.setCameraPosition(pos); ac.setCameraDirection((center-pos):normalize(),vec3(0,1,0)); ac.setCameraFOV(65)
  end
end
local function updateRealtime(j,s)
  local a=j.audio; local pass=j.passes[j.p]; local now=ui.time()
  local why=audioError(a)
  if why then
    if j.phase=='rt_capture' then
      if not a.failureNoted then audioNote(j,'Audio failed during playback; continuing video: '..tostring(why)); a.failureNoted=true end
    else finish(false,why); return end
  end
  if j.phase=='rt_ready' then
    if now>a.deadline then finish(false,'WASAPI initialization timed out (requires supported Windows process-loopback API)'); return end
    if not io.fileExists(a.prefix..'.ready') then return end
    if stopNear(j,ac.getUI()) or j.stopOverlayVisible then return end
    if not a.initial then if not pending then rtScreenshot(j,0,true) end; return end
    if math.abs(s.replayPlaybackRate or 0)>0.001 then finish(false,'Replay moved before real-time capture'); return end
    -- Calibrate clocks once per view, before the existing playback command.
    if not a.clockSent then
      a.clockSent=syncClock(); marker(a.prefix..'.clock','clock'); return
    end
    if not a.clockMid then
      local reply=io.fileExists(a.prefix..'.clockreply') and io.load(a.prefix..'.clockreply') or nil
      local received=syncClock()
      if not reply and received-a.clockSent<1 then return end
      a.clockRTT=received-a.clockSent; a.clockMid=(a.clockSent+received)*0.5
      if type(reply)=='string' and reply:match('^%d+$') and a.clockRTT<0.25 then a.clockRef=reply end
      audioNote(j,string.format('Audio clock handshake: %.1fms | %s',a.clockRTT*1000,a.clockRef and 'OK' or 'fallback'))
    end
    a.startFrame=s.replayCurrentFrame; a.direct=replayCommand(j)
    audioNote(j,'Play request: '..(a.direct and ('CSP '..tostring(j.replayCommand)) or ('Ctrl + key '..j.replayKey))..' | rate='..tostring(s.replayPlaybackRate)..' frame='..tostring(a.startFrame))
    marker(a.prefix..'.go',a.direct and 'external' or 'go'); a.go=true; a.deadline=now+5; j.phase='rt_play'
    return
  end
  local rate=s.replayPlaybackRate or 0
  if j.phase=='rt_play' then
    -- CSP 0.2.11 does not document the unit of replayPlaybackRate correctly.
    -- Observe actual forward progress, then validate speed against wall time.
    if s.replayCurrentFrame<=a.startFrame then
      if now>a.deadline then finish(false,'Replay did not advance; check Pause Replay binding. Reported rate='..tostring(rate)..' frame='..tostring(s.replayCurrentFrame)) end
      return
    end
    audioNote(j,'Replay advancing: rate='..tostring(rate)..' frame='..tostring(s.replayCurrentFrame)..' frameMs='..tostring(s.replayFrameMs))
    a.playSeen=true; j.phase='rt_capture'
    -- Replay frame is the start anchor. A frame or callback of start jitter is
    -- possible; the clock controls slot pacing from this point onward.
    local elapsed=math.max(0,(s.replayCurrentFrame-j.first)*s.replayFrameMs/1000)
    if elapsed>0.3 then finish(false,'Replay start latency too high'); return end
    j.rtT0=syncClock()-elapsed
    a.syncStart=j.rtT0
    writeRT(j,j.lastJPEG,0)
    report(string.format('REC %d/%d | 1x replay + game audio',j.p,#j.passes))
  end
  if j.phase~='rt_capture' then return end
  if rate<0 then finish(false,'Replay reversed during recording'); return end
  if pass[2]==2 and not cameraMatches(s,pass) then finish(false,'Cockpit camera changed during recording'); return end
  realCamera(j,pass)
  local wall=syncClock()
  local elapsed=wall-j.rtT0
  local replayElapsed=(s.replayCurrentFrame-j.first)*s.replayFrameMs/1000
  a.syncLastTime=wall; a.syncLastReplay=replayElapsed
  if elapsed>0.6 and math.abs(replayElapsed-elapsed)>0.35 then finish(false,string.format('Replay is not advancing at 1x: replay %.3fs / wall %.3fs, reported rate %s; lower FPS or use native capture',replayElapsed,elapsed,tostring(rate))); return end
  if replayElapsed>=j.count/j.fps then endRealtime(j,true,nil,true); return end
  -- Keep the stop panel usable, but never record it. During interaction, the
  -- missed slots will hold the last clean frame; do not stop the replay clock.
  if stopNear(j,ac.getUI()) or j.stopOverlayVisible then return end
  if pending then if now-j.request>2 then finish(false,'Real-time screenshot timeout') end; return end
  -- The replay frame index is quantized to source frames (30 ms in this
  -- replay). Keep capture requests near the CFR slots, rather than flooring
  -- that index into an earlier slot. Wall time is only a pacing hint; the
  -- observed replay timeline is still used to label each image.
  local stamp=math.max(0,replayElapsed)
  local slot=math.min(j.count-1,math.floor(stamp*j.fps+0.5))
  if slot>=j.k then rtScreenshot(j,stamp,false) end
end
local function update(dt)
  clock=clock+ac.getDeltaT(); tick=tick+1
  cleanup.retry()
  if not job then
    updatePreview(ac.getSim())
    detectCockpit(ac.getSim())
    autoUpdate(ac.getSim())
    if scan then scanUpdate() end
    return
  end
  local j=job
  local s=ac.getSim()
  if ac.isKeyDown(ac.KeyIndex.Control) and ac.isKeyDown(ac.KeyIndex.F9) then j.stop=true end
  if j.rtEnd then
    if j.stop then j.rtEnd.ok=false; j.rtEnd.advance=false; j.rtEnd.reason='Cancelled' end
    if not s.isReplayActive then j.rtEnd.ok=false; j.rtEnd.advance=false; j.rtEnd.reason='Replay closed' end
    if j.stopAndSave and j.rtEnd.advance then j.rtEnd.advance=false; j.rtEnd.reason='Stopped by user' end
    updateRealtimeEnd(j,s); return
  end
  if j.stop or not s.isReplayActive then
    j.stop=true
    if j.real or not pending or ui.time()-j.request>10 then finish(false,'Cancelled or replay closed') end
    return
  end
  if j.stopAndSave then
    if j.real or not pending or ui.time()-j.request>10 then stopAndSave(j) end
    return
  end
  if tick<j.readyTick then return end
  local current=j.passes[j.p]
  if pending and not j.audio then if ui.time()-j.request>10 then pending=false; finish(false,'Screenshot timeout') end; return end
  if j.hud then
    local ready,why=hudReady(j)
    if not ready then
      j.hud.notReadySince=j.hud.notReadySince or ui.time()
      if ui.time()-j.hud.notReadySince>=4 then finish(false,'HUD Override: '..why) end
      return
    end
    if j.hud.notReadySince then j.hud.notReadySince=nil; j.readyTick=tick+2; return end
  end
  if j.audio then
    if current and current[2]==2 and not cameraMatches(s,current) then finish(false,'Cockpit camera changed'); return end
    if current and current[2]==2 then mount.apply(current[1],s) end
    updateRealtime(j,s); return
  end
  if j.p>#j.passes then finish(true); return end
  if stopNear(j,ac.getUI()) then j.stopHover=true; return end
  if j.stopHover then
    j.stopHover=false
    -- Hovering may take longer than the ordinary seek timeout.
    j.seekDeadline=ui.time()+2
  end
  local pass=j.passes[j.p]
  local f=j.first+j.k*j.step
  if j.phase=='seek' then
    if j.k==0 then
      selectPassCamera(pass)
    end
    ac.setReplayPosition(math.floor(f),f%1)
    j.phase='settle'
    j.wait=clock+(j.fast and (j.k==0 and 0.20 or 0) or 0.12)
    j.seekTick=tick
    j.waitTick=tick+((j.fast and j.k>0) and 1 or 2)
    j.seekDeadline=ui.time()+2
    return
  end
  if clock<j.wait or tick<j.waitTick then return end
  -- Do not capture until the engine reports the requested replay frame.
  -- Some implementations can report the adjacent frame for fractional seeks.
  local actual=s.replayCurrentFrame
  if math.abs(s.replayPlaybackRate or 0)>0.001 then finish(false,'Replay moved: pause replay before export'); return end
  if math.abs(actual-math.floor(f))>1 or (j.fast and j.k>0 and tick<j.seekTick+2 and actual==j.previousActual and math.floor(f)~=j.previousTarget and actual~=math.floor(f)) then
    if ui.time()>=j.seekDeadline then finish(false,'Replay did not settle: pause replay before export') end
    return
  end
  -- A camera switch can settle asynchronously after a replay seek.
  if pass[2]==2 and not cameraMatches(s,pass) then
    if ui.time()>=j.seekDeadline then finish(false,'Cockpit camera or driver did not settle'); return end
    selectPassCamera(pass)
    j.waitTick=tick+1; return
  end
  if pass[2]==2 then mount.apply(pass[1],s) end
  if pass[2]==2 and j.phase=='settle' and j.k==0 then
    j.phase='capture'; j.waitTick=tick+2; return
  end
  if pass[2]==3 and j.phase=='settle' then
    local ca,cb=ac.getCar(a),ac.getCar(b)
    local center=(ca.position+cb.position)*0.5
    local pos=center+vec3(0,math.max(15,(ca.position-cb.position):length()),0)-ca.look*5
    ac.setCameraPosition(pos); ac.setCameraDirection((center-pos):normalize(),vec3(0,1,0)); ac.setCameraFOV(65)
    if j.phase=='settle' then j.phase='capture'; j.wait=clock+(j.fast and 0 or 0.12); j.waitTick=tick+1; return end
  end
  -- Wait until the HUD callback has rendered without our control.
  -- The regular settle step usually covers this; never capture a visible button.
  if j.stopOverlayVisible then
    j.overlayWait=j.overlayWait or ui.time()
    if ui.time()-j.overlayWait>3 then finish(false,'Stop control did not hide; retry export') end
    return
  end
  j.overlayWait=nil
  if j.real then startAudio(j); return end
  j.previousActual=actual; j.previousTarget=math.floor(f)
  pending=true; j.request=ui.time()
  local ok,err=pcall(ac.makeSimpleScreenshot,ac.ScreenshotFormat.JPG,function(e,data)
    if job~=j then return end
    pending=false
    if j.stop then finish(false,'Cancelled'); return end
    if j.stopAndSave then stopAndSave(j); return end
    if e or type(data)~='string' then finish(false,'Screenshot failed: '..tostring(e)); return end
    local written,why=pcall(appendFrame,j,data)
    if not written then finish(false,why); return end
    j.k=j.k+1
    if j.k>=j.count then j.k=0; j.p=j.p+1 end
    j.phase='seek'
  end)
  if not ok then pending=false; finish(false,tostring(err)) end
end
function script.update(dt)
  local ok,err=xpcall(function() update(dt) end,debug.traceback)
  if not ok then if job then finish(false,err) elseif scan then stopScan(tostring(err)) else report(err) end end
end
local function driver(label,value,optional)
  ui.setNextItemWidth(math.max(1,ui.availableSpaceX()-150))
  ui.combo(label,value<0 and 'None' or name(value),0,function()
    if optional and ui.selectable('None',value<0) then value=-1 end
    local used={}
    for _,i in ipairs(reportDrivers()) do if i~=value then used[i]=true end end
    for i=0,ac.getSim().carsCount-1 do
      if not used[i] and ui.selectable(name(i)..'##'..i,value==i) then value=i end
    end
  end)
  return value
end
local panel={page=1,titles={'Incidents','Drivers','Cameras','Recording','HUD & files'}}
local function pair(left,right)
  local w=math.max(1,(ui.availableSpaceX()-8)/2)
  local a1=ui.button(left,vec2(w,32))
  ui.sameLine(0,8)
  return a1,ui.button(right,vec2(w,32))
end
local function setting(label,description,value)
  local changed=ui.checkbox(label,value)
  if description then hint(description) end
  if changed then return not value end
  return value
end
local function slider(label,value,low,high,fmt)
  ui.setNextItemWidth(math.max(90,ui.availableSpaceX()-176))
  local power=fmt and (fmt:find('%.1f',1,true) or fmt:find('%.2f',1,true)) and 1 or true
  return ui.slider(label,value,low,high,fmt or '%.0f',power)
end
local function drawDrivers(sim)
  section('REPORT PAIR')
  hint('The first two drivers determine the filename. Check their order before recording.')
  if not sim.isReplayActive then hint('Open a replay to choose drivers.'); return end
  a=driver('Reporting driver',a,false)
  b=driver('Reported driver',b,false)
  if wideButton('Swap drivers') then a,b=b,a; confirmed=false;stopPreview() end
  section('SESSION')
  local detected=sessionFor(sim,activePath or loadedPath)
  local choices={'auto','quali','race'}
  local labels={auto='Auto',quali='Qualifying',race='Race'}
  ui.setNextItemWidth(math.max(100,ui.availableSpaceX()-135))
  ui.combo('Session type',labels[sessionOverride],0,function()
    for _,v in ipairs(choices) do if ui.selectable(labels[v],sessionOverride==v) then sessionOverride=v end end
  end)
  hint(detected=='race' and 'Race uses the lap of the reporting driver at the current replay frame.' or
    detected=='quali' and 'Qualifying clips always use lap0.' or 'Session unknown. Choose Race or Qualifying above.')
  if validDrivers(reportDrivers(),sim) and wideButton('Preview filename') then
    local ok,result,id=pcall(reportFilename,sim,a,b)
    if ok then report(availableMP4(folder,result,'',id) or 'No free filename available.') else report(tostring(result)) end
  end
  hint('The filename ends with the LFM session ID when available. Duplicate names get a counter.')
  section('EXTRA DRIVERS')
  hint('Each extra driver adds a chase and a cockpit view. Selecting another incident clears this list.')
  for i=1,3 do extraDrivers[i]=driver('Extra driver '..i,extraDrivers[i],true) end
end
local function drawCockpit(sim)
  section('CAMERA SEQUENCE')
  ui.textWrapped('Chase2 for both drivers, then both cockpit views.')
  hint('Extra drivers follow the main pair. The overhead view is always last.')
  overhead=setting('Add overhead view','Shows both cars from above to clarify their relative positions.',overhead)
  section('COCKPIT VIEW   /   F1')
  hint('Use a Replay preset in Content Manager to show hands and the wheel automatically. Preview both drivers before recording.')
  ui.treeNode('One-time setup: Presets per mode',function()
    ui.textWrapped('1. In Content Manager > Settings > Assetto Corsa > Video, save your usual driving preset.')
    ui.textWrapped('2. In View & UI, uncheck "Hide driver arms" and "Hide steering wheel". Return to Video and save a separate preset named "LFM Replay".')
    ui.textWrapped('3. Restore your usual driving preset. Enable Presets per mode and add a Replay rule. Set Video settings to "LFM Replay".')
    hint('The rule applies to every replay launched from Content Manager. If AC is already open, close it and relaunch the replay.')
  end)
  mount.enabled=setting('Temporary cockpit override','The recorder remembers these settings across replays. Your driving view is restored after each F1 preview or recording.',mount.enabled)
  if mount.enabled then
    mount.back=slider('Seat back (cm)',mount.back,-30,65)
    mount.height=slider('Height (cm)',mount.height,-25,25)
    mount.pitch=slider('Pitch (degrees)',mount.pitch,-20,20,'%.1f')
    mount.fov=slider('Field of view',mount.fov,35,100)
    hint('Seat and pitch adjustments are relative to each driver. FOV is the same for all drivers.')
    if wideButton('Reset override defaults') then mount.back,mount.height,mount.pitch,mount.fov=20,3,0,60 end
  end
  mount.save()
  if mount.error then ui.textWrapped(mount.error) end
  if not sim.isReplayActive then return end
  section('PREVIEW')
  for _,i in ipairs(reportDrivers()) do
    if wideButton('Preview   /   '..name(i)..'##cockpit'..i) then previewCockpit(i) end
  end
end
local function drawRecording(sim)
  section('CLIP LENGTH')
  before=whole(slider('Before contact',before,2,20,'%.0f s'),8,2,20)
  after=whole(slider('After contact',after,2,20,'%.0f s'),6,2,20)
  if prefs.secondsBefore~=before then prefs.secondsBefore=before end
  if prefs.secondsAfter~=after then prefs.secondsAfter=after end
  hint(string.format('%d seconds per view, using the paused frame as the contact point.',before+after))
  section('CAPTURE')
  realMode=setting('Record game audio',realMode and 'Plays the replay at 1x. Keep AC in focus. Only game audio is captured.' or 'Silent capture steps through the replay frame by frame.',realMode)
  if prefs.realTimeAudio~=realMode then prefs.realTimeAudio=realMode end
  local rate=whole(slider('Frame rate',realMode and realFPS or fps,15,60,'%.0f FPS'),30,15,60)
  if realMode then realFPS=rate; if prefs.realTimeFPS~=rate then prefs.realTimeFPS=rate end
  else fps=rate; if prefs.outputFPS~=rate then prefs.outputFPS=rate end end
  hint('Start at 30 FPS. Higher rates can repeat frames if the game cannot capture them fast enough.')
  if realMode then
    local delay=whole(slider('Audio delay',prefs.audioDelayMs,-500,500,'%.0f ms'),0,-500,500)
    if prefs.audioDelayMs~=delay then prefs.audioDelayMs=delay end
    hint('Positive values play audio later. Negative values play it earlier. Leave at zero unless the offset is consistent.')
    if delay~=0 and ui.button('Reset delay') then prefs.audioDelayMs=0 end
  end
  section('MP4 QUALITY')
  local names={'Compact','Balanced','High detail'}
  ui.setNextItemWidth(math.max(100,ui.availableSpaceX()-128))
  ui.combo('Video quality',names[quality],0,function()
    for i,v in ipairs(names) do if ui.selectable(v,i==quality) then quality=i; prefs.quality=i end end
  end)
  hint(({'Smaller files for slower uploads. Fine details may soften.','Recommended for most reports. Preserves HUD text at a moderate file size.','Higher bitrate for busy scenes and small text. Uses more space.'})[quality])
  hint('Windows Media Foundation   /   H.264 video'..(realMode and '   /   AAC stereo' or ''))
  ui.treeNode('Advanced capture options',function()
    fastCapture=setting('Fast capture','Reduces waiting after a seek. Turn off if silent clips have repeated frames.',fastCapture)
    hidePanel=setting('Hide recorder during capture','Keeps the recorder out of the picture. HUD override always hides it.',hidePanel)
    hint('Ctrl+F9 discards the recording. Use Stop & save to keep a partial clip.')
  end)
end
local function drawFiles(sim)
  section('GAME OVERLAYS')
  local auto=setting('Manage HUD during export','Temporarily shows Pedals, Realtime and driver names. Other app windows are hidden and restored after capture.',hudOverride)
  if auto~=hudOverride then hudOverride=auto; prefs.hudOverride=auto; confirmed=false end
  if hudOverride then hint('If an overlay is missing, open it once from the AC sidebar. Use Ctrl+L if names are hidden.')
  else hint('Show Pedals and Realtime manually. Press Ctrl+L to toggle driver names.') end
  ui.textColored(sim.driverNamesShown and 'Driver names visible' or 'Driver names hidden',sim.driverNamesShown and palette.good or palette.damage)
  section('SAVE LOCATION')
  ui.textWrapped(folder)
  local choose,reset=pair('Change folder','Use default')
  if choose then chooseExportFolder() end
  if reset and not choosingFolder then folder=defaultFolder; prefs.exportFolder=folder end
  if io.dirExists(folder) and wideButton('Open recordings folder') then os.openInExplorer(folder) end
  hint('Keep space available for temporary frames and audio. They are removed once the MP4 is saved.')
  ui.treeNode('Diagnostics',function()
    ui.textWrapped(string.format('Frame %s   /   %.2f ms per frame   /   Rate %s',tostring(sim.replayCurrentFrame),sim.replayFrameMs or 0,tostring(sim.replayPlaybackRate)))
    if ui.button('Log HUD windows') then
      local ok,err=pcall(function()
        for _,w in ipairs(ac.getAppWindows()) do ac.log('[IncidentRecorder HUD] '..tostring(w.name)..' | '..tostring(w.title)..' | visible='..tostring(w.visible)) end
      end)
      report(ok and 'HUD windows written to CSP log' or tostring(err))
    end
    if ui.button('Save test screenshot') then
      local path=folder..'/ACIR_test_'..os.date('%Y%m%d_%H%M%S')..'.jpg'
      ac.makeSimpleScreenshot(ac.ScreenshotFormat.JPG,function(e,data)
        local ok,result=pcall(function() ensureFolder(folder); return not e and data and not io.fileExists(path) and io.save(path,data,true) end)
        report(ok and result and 'Saved '..path or 'Screenshot failed')
      end)
    end
  end)
end
local function showProgress(title,value,subtext)
  section(title)
  ui.progressBar(value,vec2(-1,22),string.format('%.0f%%',value*100))
  ui.textWrapped(subtext)
end
local function drawMenu(dt)
  local sim=ac.getSim()
  ui.pushFont(ui.Font.Title); ui.text('Incident Recorder'); ui.popFont()
  ui.sameLine(); ui.textColored('  /  0.9.2',palette.muted)
  if muxing then
    showProgress('ENCODING MP4',output.progress,output.target)
    hint('Keep the replay open until encoding finishes. Temporary files are deleted even if encoding fails.')
    return
  elseif job then
    local pass=job.passes[job.p]
    local fraction=math.min(1,job.n/math.max(1,job.count*#job.passes))
    showProgress('RECORDING',fraction,pass and string.format('View %d of %d   /   %s   /   %s',job.p,#job.passes,name(pass[1]),cameraLabel(pass)) or 'Finishing capture')
    hint(status)
    if job.n>0 then hint(string.format('About %.0f seconds left',math.max(0,(ui.time()-job.started)*(1-fraction)/math.max(0.001,fraction)))) end
    if wideButton('Stop & save partial clip',true,38) then job.stopAndSave=true end
    if wideButton('Discard recording') then job.stop=true end
    return
  elseif scan then
    wideButton('Start recording    /    Waiting for scan',false,40)
    showProgress('SCANNING REPLAY',scan.frame/1000,scan.frame<450 and 'Reading car positions' or 'Checking possible contacts')
    if wideButton('Cancel scan') then attempted=true; stopScan('Scan cancelled') end
    return
  end
  local views=#reportPasses(reportDrivers(),overhead)
  local duration=views*(before+after)
  local rate=realMode and realFPS or fps
  ui.textColored(string.format('%d views    /    %d s    /    %d FPS    /    %s    /    %s',views,duration,rate,realMode and 'Game audio' or 'Silent','F1 cockpit'),duration>180 and palette.damage or palette.light)
  local ready=readyForExport(sim)
  if cockpit.pending and wideButton('Restore driving settings') then report(restoreDriving() or 'Driving settings restored for your next launch.');return end
  local issue
  if not sim.isReplayActive then issue='Open a saved replay to begin.'
  elseif cockpit.error then issue=cockpit.error
  elseif not ready then issue='Waiting for replay data.'
  elseif duration>180 then issue='Over 180 s. Shorten the clip or remove views.'
  elseif not validDrivers(reportDrivers(),sim) then issue='Choose two different drivers in Drivers.'
  elseif math.abs(sim.replayPlaybackRate or 0)>0.001 then issue='Pause the replay at the incident.'
  elseif not hudOverride and not sim.driverNamesShown then issue='Press Ctrl+L to show driver names.' end
  if sim.isReplayActive and (hidden(sim) or cockpit.restart) then
    ui.textWrapped('F1 cockpit: arms or wheel may be hidden. See Cameras > One-time setup, then relaunch the replay.')
  end
  if sim.isReplayActive and validDrivers(reportDrivers(),sim) then
    ui.textWrapped(name(a)..'   vs   '..name(b))
  end
  if sim.isReplayActive and not hudOverride and ui.checkbox('I checked Pedals, Realtime and driver names',confirmed) then confirmed=not confirmed end
  if not issue and not hudOverride and not confirmed then issue='Confirm the HUD above to start recording.'
  elseif not issue and (choosingFolder or picking) then issue='Close the file or folder dialog first.' end
  local pressedRecord=wideButton('Start recording    /    '..duration..' s    /    MP4',not issue,40)
  if issue then
    ui.textWrapped(issue)
  elseif pressedRecord then
    local ok,err=xpcall(start,debug.traceback)
    if not ok then if job then finish(false,err) else report('Start error: '..tostring(err)) end end
    if job then return end
  end
  ui.dummy(vec2(0,3))
  local gap=5
  local w=math.max(1,math.floor((ui.availableSpaceX()-gap*4)/5))
  for i,title in ipairs(panel.titles) do
    if i>1 then ui.sameLine(0,gap) end
    if panel.page==i then ui.pushStyleColor(ui.StyleColor.Button,rgbm(0.025,0.39,0.38,1)) end
    local pressed=ui.button(title,vec2(w,34))
    if panel.page==i then ui.popStyleColor() end
    if pressed and panel.page~=i then stopPreview(); panel.page=i end
  end
  local reserve=66+(mount.preview and 35 or 0)
  ui.childWindow('RecorderPage'..panel.page,vec2(0,math.max(65,ui.availableSpaceY()-reserve)),false,0,function()
    local pages={scannerUI,drawDrivers,drawCockpit,drawRecording,drawFiles}
    pages[panel.page](sim)
  end)
  if scan then return end
  ui.separator()
  if mount.preview and wideButton('End preview') then stopPreview() end
  if status~='Ready' then ui.textWrapped(status) end
  if lastPath~='' then
    ui.textWrapped(lastPath)
    if ui.itemHovered() then ui.setTooltip('Click to show in Explorer') end
    if ui.itemClicked() then os.showInExplorer(lastPath) end
  end
end



local themeColors={
  { 'Text',palette.text }, {'TextDisabled',palette.muted},
  {'ChildBg',rgbm(0.065,0.09,0.125,1)}, {'PopupBg',rgbm(0.12,0.14,0.17,0.98)},
  {'Border',rgbm(0.28,0.32,0.38,0.75)}, {'FrameBg',rgbm(0.105,0.15,0.20,1)},
  {'FrameBgHovered',rgbm(0.24,0.28,0.34,1)}, {'FrameBgActive',rgbm(0.29,0.33,0.39,1)},
  {'Button',rgbm(0.15,0.21,0.28,1)}, {'ButtonHovered',rgbm(0.31,0.36,0.43,1)}, {'ButtonActive',rgbm(0.36,0.41,0.49,1)},
  {'Header',rgbm(0.22,0.29,0.36,1)}, {'HeaderHovered',rgbm(0.28,0.36,0.44,1)}, {'HeaderActive',rgbm(0.33,0.40,0.48,1)},
  {'CheckMark',palette.accent}, {'SliderGrab',palette.accent}, {'SliderGrabActive',palette.damage},
  {'Tab',rgbm(0.16,0.19,0.23,1)}, {'TabHovered',rgbm(0.11,0.32,0.36,1)}, {'TabActive',rgbm(0.03,0.39,0.38,1)},
  {'TabUnfocused',rgbm(0.16,0.19,0.23,1)}, {'TabUnfocusedActive',rgbm(0.11,0.32,0.36,1)},
  {'Separator',rgbm(0.32,0.36,0.42,0.7)}, {'PlotHistogram',palette.accent},
  {'ScrollbarGrab',rgbm(0.36,0.40,0.46,1)}
}
local themeVars={{'FrameRounding',5},{'ChildRounding',6},{'GrabRounding',4},{'TabRounding',4},
  {'FramePadding',vec2(8,5)},{'ItemSpacing',vec2(8,5)}}
function script.windowMain(dt)
  for _,v in ipairs(themeColors) do ui.pushStyleColor(ui.StyleColor[v[1]],v[2]) end
  for _,v in ipairs(themeVars) do ui.pushStyleVar(ui.StyleVar[v[1]],v[2]) end
  local ok,err=xpcall(function() drawMenu(dt) end,debug.traceback)
  ui.popStyleVar(#themeVars); ui.popStyleColor(#themeColors)
  if not ok then report('Menu error: '..tostring(err)) end
end
-- Register a non-exclusive drawing callback: returning nil never replaces the HUD.
-- If unavailable, the original Ctrl+F9 cancellation and main-window control still work.
local overlayOK,overlayHandle=pcall(function()
  return ui.onExclusiveHUD(function(mode)
    if not job or not stopOverlayAvailable then return end
    local ok,err=xpcall(function() drawStopOverlay(mode) end,debug.traceback)
    if not ok then
      stopOverlayAvailable=false; job.stopOverlayVisible=false
      pcall(ac.log,'[IncidentRecorder] Stop control unavailable: '..tostring(err))
    end
  end)
end)
stopOverlayAvailable=overlayOK
if not overlayOK then pcall(ac.log,'[IncidentRecorder] Stop control unavailable; use Ctrl+F9') end
ac.onRelease(function()
  pcall(stopPreview)
  if output.capture then cleanup.run(output.capture) end
  mount.reset()
  if scan then pcall(stopScan,'Released') end
  if job then
    local j=job
    if j.audio then pcall(nativeStop,j) end
    job=nil
    pcall(restore,j)
    local warning=mergeWarnings(restoreDriving(),restoreHUD(j))
    if warning then report(warning) end
    cleanup.run(j)
  elseif cockpit.loaded then
    -- Close a prepared replay without recording. The first restart, before
    -- the prepared settings have been loaded, must leave the backup intact.
    restoreDriving()
  end
end)
