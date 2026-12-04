-- Health of a child Application, as the root app-of-apps sees it. Sync waves
-- in argocd/apps wait on this, so it must not report Healthy too early.
--
-- A new Application reports Healthy before its first sync: it has no
-- resources yet, so nothing is unhealthy. Passing that straight through let
-- every wave start within seconds of the one before it. APIM and AM then
-- came up before ztunnel was ready, could not reach MongoDB through the mesh,
-- and hung until their startup probes killed them.
--
-- So: Progressing until the Application is Synced with no sync running, and
-- only then its own health.
hs = {}
hs.status = "Progressing"
hs.message = "waiting for the first sync"

if obj.status == nil then
  return hs
end

local op = obj.status.operationState
if op ~= nil and (op.phase == "Running" or op.phase == "Terminating") then
  hs.message = "sync in progress"
  return hs
end

if obj.status.sync == nil or obj.status.sync.status ~= "Synced" then
  hs.message = "not synced yet"
  return hs
end

if obj.status.health ~= nil and obj.status.health.status ~= nil then
  hs.status = obj.status.health.status
  hs.message = obj.status.health.message or ""
end
return hs
