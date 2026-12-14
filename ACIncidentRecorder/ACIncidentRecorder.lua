local status,lastPath="Ready",""
local function report(msg) status=tostring(msg); pcall(ac.log, "[IncidentRecorder] "..status) end
local clock=0
local fps=30
local folder = ac.dirname() .. '/recordings'
local function u16(n) return string.char(n%256, math.floor(n/256)%256) end
local function u32(n) return u16(n%65536)..u16(math.floor(n/65536)%65536) end
local function chunk(id, data) return id..u32(#data)..data..(#data%2==1 and '\0' or '') end
local function list(id,data) return chunk('LIST',id..data) end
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
-- Stream JPEG chunks directly to disk; only the small AVI index stays in RAM.
local function header(c)
  local n,w,h,max,rate=c.n,c.w,c.h,c.max,c.fps
  local avih=u32(math.floor(1000000/rate))..u32(max*rate)..u32(0)..u32(16)..u32(n)..u32(0)..u32(1)..u32(max)..u32(w)..u32(h)..string.rep('\0',16)
  local strh='vidsMJPG'..u32(0)..u16(0)..u16(0)..u32(0)..u32(1)..u32(rate)..u32(0)..u32(n)..u32(max)..u32(4294967295)..u32(0)..u16(0)..u16(0)..u16(w)..u16(h)
  local strf=u32(40)..u32(w)..u32(h)..u16(1)..u16(24)..'MJPG'..u32(w*h*3)..string.rep('\0',16)
  return list('hdrl',chunk('avih',avih)..list('strl',chunk('strh',strh)..chunk('strf',strf)))
end
local function write(f,...)
  local ok,err=f:write(...); if not ok then error(err or 'Disk write failed') end
end
local function seek(f,pos) assert(f:seek('set',pos)) end
local function appendFrame(c,j)
  local w,h=dimensions(j); assert(w and h,'Invalid JPEG')
  if not c.file then
    io.createDir(folder)
    c.path=folder..'/'..os.date('%Y%m%d_%H%M%S')..'_'..math.floor(clock*1000)..'.avi'
    c.file=assert(io.open(c.path..'.part','wb'))
    c.w,c.h=w,h
    local hd=header(c)
    write(c.file,'RIFF',u32(0),'AVI ',hd,'LIST',u32(0),'movi')
    c.moviSizePos=12+#hd+4
  end
  assert(w==c.w and h==c.h,'Resolution changed')
  local pad=#j%2
  assert(c.offset+#j+8+pad+(c.n+1)*16<2000000000,'AVI 2 GB limit: reduce resolution or duration')
  write(c.file,'00dc',u32(#j),j,pad==1 and '\0' or '')
  c.n=c.n+1; c.idx[c.n]='00dc'..u32(16)..u32(c.offset)..u32(#j)
  c.offset=c.offset+8+#j+pad; c.max=math.max(c.max,#j)
end
local function saveAVI(c)
  assert(c.file and c.n>0,'No frames captured')
  local f=c.file
  write(f,'idx1',u32(c.n*16))
  for _,v in ipairs(c.idx) do write(f,v) end
  local ending=assert(f:seek())
  seek(f,4); write(f,u32(ending-8))
  seek(f,12); write(f,header(c))
  seek(f,c.moviSizePos); write(f,u32(c.offset))
  assert(f:close()); c.file=nil
  assert(io.move(c.path..'.part',c.path,false),'Cannot rename completed AVI')
  return c.path
end
local function discard(c)
  if c.file then pcall(function() c.file:close() end); c.file=nil end
  if c.path then pcall(io.deleteFile,c.path..'.part') end
end
local a,b,third=0,1,-1
local before,after=8,6
local overhead,armed,confirmed=false,false,false
local mark,job,pending=nil,nil,false
-- Cockpit override: temporary per-car seat settings, never saved to disk.
local cockpitOverride = true
local sunny, fixedChase = false, false
local brighten, hidePanel, fastCapture = false, true, true
local brightness = 2.0
local tick=0
local chaseDistance, chaseHeight = 7, 2.8
local back, height, pitch, fov = 0.20, 0.03, 0, 60
local seats, activeSeat = {}, nil
local cockpitError = ''
local function resetCockpit()
  for i,v in pairs(seats) do pcall(ac.setOnboardCameraParams,i,v,false) end
  seats={}; activeSeat=nil
  if job and job.oldFov then pcall(ac.setFirstPersonCameraFOV,job.oldFov) end
end
local function applyCockpit(i)
  if not job or not cockpitOverride or not ac.getCar(i) then return end
  local ok,err=pcall(function()
    if activeSeat~=i then resetCockpit(); activeSeat=i end
    if not seats[i] then
      local v=ac.getOnboardCameraParams(i)
      seats[i]=ac.SeatParams(vec3(v.position.x,v.position.y,v.position.z),v.pitch,v.yaw)
    end
    local v=seats[i]
    ac.setOnboardCameraParams(i,ac.SeatParams(vec3(v.position.x,v.position.y+height,v.position.z-back),v.pitch+pitch,v.yaw),false)
    ac.setFirstPersonCameraFOV(fov)
    ac.setDriverVisible(i,true)
    ac.updateDriverModel(i,true)
  end)
  cockpitError=ok and '' or tostring(err)
end
local function name(i) return tostring(ac.getDriverName(i) or i) end
local function restore(j)
  if j.exposureApplied then pcall(ac.setExposureMultiplier,j.oldExposure) end
  if j.panelHidden then pcall(ac.setWindowOpen,"main",true) end
  if j.weatherApplied then pcall(ac.overrideReplayConditions,nil) end
  if j.oldFov then ac.setFirstPersonCameraFOV(j.oldFov) end
  ac.focusCar(j.focus); ac.setCurrentCamera(j.mode)
  if ac.getSim().isReplayActive then ac.setReplayPosition(j.originalFrame,0) end
  if j.mode==ac.CameraMode.Free then
    ac.setCameraPosition(j.oldPos); ac.setCameraDirection(j.oldLook,j.oldUp); ac.setCameraFOV(j.oldCameraFov)
  end
  if j.mode==ac.CameraMode.Drivable then ac.setCurrentDrivableCamera(j.drive) end
end
local function finish(ok,reason)
  local j=job; resetCockpit(); job=nil; pending=false; pcall(restore,j)
  if not ok then discard(j); report('Aborted: '..tostring(reason)); return end
  local success,path,err=pcall(saveAVI,j)
  if success and path then lastPath=path; status='Saved: review before uploading' else discard(j); status='Save failed: '..tostring(success and err or path) end
end
local function start()
  local s=ac.getSim()
  if not s.isReplayActive then report('BLOCKED: open a replay first'); return end
  if not confirmed then report('BLOCKED: tick HUD confirmation'); return end
  if not s.driverNamesShown then report('BLOCKED: enable driver names (CTRL+L)'); return end
  if math.abs(s.replayPlaybackRate or 0)>0.001 then report('BLOCKED: pause replay first'); return end
  if a==b or third==a or third==b or not ac.getCar(a) or not ac.getCar(b) or (third>=0 and not ac.getCar(third)) then report('BLOCKED: select distinct valid drivers'); return end
  if s.replayFrameMs<=0 then report('BLOCKED: replay timing unavailable'); return end
  local passes={{a,1},{b,1},{a,2},{b,2}}
  if third>=0 then passes[#passes+1]={third,1}; passes[#passes+1]={third,2} end
  if overhead then passes[#passes+1]={b,3} end
  local first=s.replayCurrentFrame-before*1000/s.replayFrameMs
  local count=math.floor((before+after)*fps)
  if first<0 or first+(count-1)*1000/fps/s.replayFrameMs>=s.replayFrames-1 then report('BLOCKED: not enough replay before/after incident'); return end
  if count*#passes/fps>180 then report('BLOCKED: report exceeds 180 seconds'); return end
  local savedFov=s.firstPersonCameraFOV
  if type(savedFov)~='number' or savedFov<=0 then report('BLOCKED: cannot safely save original cockpit FOV'); return end
  resetCockpit()
  job={passes=passes,first=first,step=1000/fps/s.replayFrameMs,count=count,p=1,k=0,n=0,idx={},offset=4,max=0,fps=fps,oldFov=savedFov,originalFrame=s.replayCurrentFrame,focus=s.focusedCar,mode=s.cameraMode,drive=s.driveableCameraMode,phase='seek',sunny=sunny,fixedChase=fixedChase,chaseDistance=chaseDistance,chaseHeight=chaseHeight}
  job.oldPos=ac.getCameraPosition(); job.oldLook=ac.getCameraDirection(); job.oldUp=ac.getCameraUp(); job.oldCameraFov=ac.getCameraFOV()
  job.brighten=brighten; job.brightness=brightness; job.oldExposure=s.exposureMultiplier; job.fast=fastCapture; job.readyTick=tick+3
  if hidePanel then
    job.panelHidden=true
    ac.setWindowOpen('main',false)
  end
  report('Rendering report (Ctrl+F9 to cancel)')
end
local listener=ac.onCarCollision(-1,function(i)
  if not armed or job or ac.getSim().isReplayActive then return end
  for k=0,ac.getSim().carsCount-1 do
    if i~=k and ac.areCarsColliding(i,k) then mark={i,k,clock}; return end
  end
end)
local function update(dt)
  clock=clock+ac.getDeltaT(); tick=tick+1
  local j=job
  if not j then return end
  local s=ac.getSim()
  if ac.isKeyDown(ac.KeyIndex.Control) and ac.isKeyDown(ac.KeyIndex.F9) then j.stop=true end
  if j.stop or not s.isReplayActive then if not pending then finish(false,'Cancelled or replay closed') end; return end
  if tick<j.readyTick then return end
  if j.brighten then
    j.exposureApplied=true
    ac.setExposureMultiplier(j.oldExposure*j.brightness)
  end
  if j.sunny then
    local weather=ac.getConditionsSet()
    weather.currentType=ac.WeatherType.Clear; weather.upcomingType=ac.WeatherType.Clear; weather.transition=0
    j.weatherApplied=true; ac.overrideReplayConditions(weather)
  end
  if pending then if clock-j.request>10 then pending=false; finish(false,'Screenshot timeout') end; return end
  if j.p>#j.passes then finish(true); return end
  local pass=j.passes[j.p]
  local f=j.first+j.k*j.step
  if j.phase=='seek' then
    if pass[2]~=2 and activeSeat~=nil then resetCockpit() end
    if j.k==0 then
    ac.focusCar(pass[1]); ac.setCurrentCamera(pass[2]==1 and ac.CameraMode.Drivable or pass[2]==2 and ac.CameraMode.Cockpit or ac.CameraMode.Free)
    if pass[2]==1 then
      if j.fixedChase then ac.setCurrentCamera(ac.CameraMode.Free) else ac.setCurrentDrivableCamera(ac.DrivableCamera.Chase2) end
    end
    end
    ac.setReplayPosition(math.floor(f),f%1)
    j.phase='settle'; j.wait=clock+(j.fast and (j.k==0 and 0.20 or 0) or 0.12); j.waitTick=tick+2; return
  end
  if clock<j.wait or tick<j.waitTick then return end
  if pass[2]==2 and j.phase=='settle' and j.k==0 then
    applyCockpit(pass[1]); j.phase='capture'; j.waitTick=tick+2; return
  end
  if math.abs(s.replayCurrentFrame-math.floor(f))>1 then finish(false,'Replay moved: pause replay before export'); return end
  if pass[2]==1 and j.fixedChase then
    local car=assert(ac.getCar(pass[1]),'Driver unavailable')
    local forward=vec3(car.look.x,0,car.look.z):normalize()
    local target=car.position+vec3(0,0.8,0)
    local pos=car.position-forward*j.chaseDistance+vec3(0,j.chaseHeight,0)
    ac.setCameraPosition(pos); ac.setCameraDirection((target-pos):normalize(),vec3(0,1,0)); ac.setCameraFOV(60)
    if j.phase=='settle' then j.phase='capture'; j.wait=clock+(j.fast and 0 or 0.12); j.waitTick=tick+1; return end
  end
  if pass[2]==3 then
    local ca,cb=ac.getCar(a),ac.getCar(b)
    local center=(ca.position+cb.position)*0.5
    local pos=center+vec3(0,math.max(15,(ca.position-cb.position):length()),0)-ca.look*5
    ac.setCameraPosition(pos); ac.setCameraDirection((center-pos):normalize(),vec3(0,1,0)); ac.setCameraFOV(65)
    if j.phase=='settle' then j.phase='capture'; j.wait=clock+(j.fast and 0 or 0.12); j.waitTick=tick+1; return end
  end
  pending=true; j.request=clock
  local ok,err=pcall(ac.makeSimpleScreenshot,ac.ScreenshotFormat.JPG,function(e,data)
    if job~=j then return end
    pending=false
    if e or type(data)~='string' or not dimensions(data) then finish(false,'Screenshot failed: '..tostring(e)); return end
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
  if not ok then if job then finish(false,err) else report(err) end end
end
local function driver(label,value,optional)
  ui.combo(label,value<0 and 'None' or name(value),0,function()
    if optional and ui.selectable('None',value<0) then value=-1 end
    for i=0,ac.getSim().carsCount-1 do
      if ui.selectable(name(i)..'##'..i,value==i) then value=i end
    end
  end)
  return value
end
function script.windowMain(dt)
  ui.textWrapped(status)
  if job then
    ui.text(string.format('View %d/%d | %d frames',job.p,#job.passes,job.n))
    if ui.button('Cancel export') then job.stop=true end
  else
    if ui.checkbox('Detect live contacts (marker only)',armed) then armed=not armed end
    if mark then
      ui.textWrapped('Last contact: '..name(mark[1])..' / '..name(mark[2]))
      if ui.button('Use marked drivers') then a,b=mark[1],mark[2] end
    end
    a=driver('Reporting driver',a,false); b=driver('Reported driver',b,false); third=driver('Third party',third,true)
    local sim=ac.getSim()
    ui.tabBar('RecorderSettings',function()
      ui.tabItem('Recording',function()
    fps=ui.slider('Output FPS',fps,15,60,'%.0f',true)
    fps=math.floor(fps+0.5)
    before=ui.slider('Seconds before',before,2,20,'%.0f',true)
    after=ui.slider('Seconds after',after,2,20,'%.0f',true)
    if ui.checkbox('Optional overhead view',overhead) then overhead=not overhead end
    if ui.checkbox('Hide recorder during export',hidePanel) then hidePanel=not hidePanel end
    if ui.checkbox('Fast capture (render-frame settling)',fastCapture) then fastCapture=not fastCapture end
    ui.textWrapped('Ctrl+F9 cancels export. Replay source: '..string.format('%.1f FPS',1000/math.max(1,sim.replayFrameMs)))
      end)
      ui.tabItem('Cockpit Override',function()
    if ui.checkbox('Cockpit override (all report drivers)',cockpitOverride) then cockpitOverride=not cockpitOverride; if not cockpitOverride then resetCockpit() end end
    back=ui.slider('Seat backwards (m)',back,-0.30,0.65,'%.2f',1)
    height=ui.slider('Seat height offset (m)',height,-0.25,0.25,'%.2f',1)
    pitch=ui.slider('Pitch offset (deg)',pitch,-20,20,'%.1f',1)
    fov=ui.slider('Cockpit FOV',fov,35,100,'%.0f',true)
    if ui.button('View reporting driver (no override)') then ac.focusCar(a); ac.setCurrentCamera(ac.CameraMode.Cockpit) end
    if ui.button('View reported driver (no override)') then ac.focusCar(b); ac.setCurrentCamera(ac.CameraMode.Cockpit) end
    if ui.button('View focused car (no override)') then ac.setCurrentCamera(ac.CameraMode.Cockpit) end
    if sim.hideSteeringWheel or sim.hideArmsInCockpit then ui.textWrapped('WARNING: AC hide wheel/arms setting active. Disable in View & UI settings; Lua cannot guarantee wheel visibility.') end
    if cockpitError~='' then ui.textWrapped('Cockpit override: '..cockpitError) end
      end)
      ui.tabItem('Chase / Weather',function()
        if ui.checkbox('Fixed rear chase (custom free camera)',fixedChase) then fixedChase=not fixedChase end
        chaseDistance=ui.slider('Chase distance (m)',chaseDistance,4,12,'%.1f',1)
        chaseHeight=ui.slider('Chase height (m)',chaseHeight,1.5,5,'%.1f',1)
        if ui.checkbox('Sunny replay override (visual only)',sunny) then sunny=not sunny end
        if ui.checkbox('Brighten export (exposure only)',brighten) then brighten=not brighten end
        brightness=ui.slider('Exposure factor',brightness,1,8,'%.1fx',1)
        ui.textWrapped('Exposure only, not time of day. Original exposure restored after export. WeatherFX/PP filter may affect results.')
        ui.textWrapped('Original weather and native Chase2 recommended for LFM evidence. Custom chase uses free camera. Sunny override keeps recorded rain values and may not work with every weather script.')
      end)
    end)
    ui.textWrapped('Pause replay at incident. Enable Pedals, Realtime, CTRL+L and moving wheel/arms. Keep HUD visible.')
    if ui.checkbox('I verified HUD and paused replay',confirmed) then confirmed=not confirmed end
    if ui.button('Export LFM report') then
      report('Export clicked')
      local ok,err=xpcall(start,debug.traceback)
      if not ok then if job then finish(false,err) else report('Start error: '..tostring(err)) end end
    end
    ui.textWrapped('Export status: '..status)
    ui.textWrapped(string.format('Replay: %s | Rate: %s | Names: %s | HUD confirmed: %s',tostring(sim.isReplayActive),tostring(sim.replayPlaybackRate),tostring(sim.driverNamesShown),tostring(confirmed)))
    ui.textWrapped(string.format('Frame: %s / %s | Frame ms: %s',tostring(sim.replayCurrentFrame),tostring(sim.replayFrames),tostring(sim.replayFrameMs)))
    if ui.button('Test screenshot (JPG)') then
      local ok,err=pcall(ac.makeSimpleScreenshot,ac.ScreenshotFormat.JPG,function(e,data)
        if e or type(data)~='string' then report('Screenshot error: '..tostring(e)); return end
        local success,result=pcall(function() io.createDir(folder); return io.save(folder..'/test.jpg',data) end)
        report(success and result and 'Test saved: '..folder..'/test.jpg' or 'Test write failed: '..tostring(result))
      end)
      if not ok then report(err) end
    end
  end
  if lastPath~='' then ui.textWrapped(lastPath) end
end
ac.onRelease(function() if job then local j=job; resetCockpit(); job=nil; pcall(restore,j); discard(j) end end)
