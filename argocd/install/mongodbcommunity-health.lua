-- Health of a MongoDBCommunity replica set. Argo CD has no built-in check
-- for it, so it called the resource Healthy the moment it was applied:
-- gravitee-data went Healthy before mongodb-0 existed, and APIM and AM
-- (wave 2) started against no database and were restarted by their startup
-- probes. The operator sets status.phase to Running once the replica set is
-- configured.
hs = {}
hs.status = "Progressing"
hs.message = "waiting for the replica set"
if obj.status ~= nil and obj.status.phase ~= nil then
  if obj.status.phase == "Running" then
    hs.status = "Healthy"
    hs.message = ""
  elseif obj.status.phase == "Failed" then
    hs.status = "Degraded"
    hs.message = obj.status.message or "Failed"
  else
    hs.message = obj.status.phase
  end
end
return hs
