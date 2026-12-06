-- Route handoffs through the stock AI API. Keep this state in the vehicle VM: GE's graph acknowledgement can
-- arrive after another rebuild, whereas mapmgr.mapData identifies the graph the AI actually has.
local M = {}
local lastPath, lastMap, lastVersion, lastSpeed, lastAggression, lastMode, lastAwareness, lastSpeedMode
local lastBypass = false
local baseSpeed, baseSpeedMode, baseAggression = nil, nil, nil
local approachActive = false
local curveActive = false
local gfxClock = 0
local lastCurveAt = -math.huge
local stuckTimer, stuckAnchorPos, escapePhase, escapeElapsed, escapeSteer, escapeCooldownUntil, lastSelfRecAt, sigWaitSince = 0, nil, nil, 0, 0, -math.huge, -math.huge, nil
local lastStuckReason, lastCurveCap, lastHazCap, lastObsHoldCap, lastDriveAct, lastDriveN = nil, nil, nil, nil, nil, nil

local passShift, passShiftUntil = 0, -math.huge
local passLaneW, reapplyPassDist, reapplyPassShift = 3.7, 40.0, false

M.CURVE_SAMPLE_S = 0.15
M.STUCK_SPEED_MS = 0.8
M.STUCK_DIST_M = 1.2
M.STUCK_WAIT_S = 5.0
M.TRAFFIC_WAIT_S = 16.0
M.ESCAPE_REV_S = 1.65
M.ESCAPE_SETTLE_S = 0.45
M.ESCAPE_COOLDOWN_S = 4.5
M.selfRecoveries = 0

local function notifyGeRecovery(escaping)
  if obj and type(obj.queueGameEngineLua) == 'function' then
    local vid = obj.getId and obj:getId() or -1
    pcall(obj.queueGameEngineLua, obj, string.format(
      'local G = package.loaded["beamngEarth/gps"]; if G and G.onAutodriveRecovery then G.onAutodriveRecovery(%d, %s, %d) end',
      vid, escaping and 'true' or 'false', M.selfRecoveries or 0))
  end
end

local function clearEscapeInputs()
  if input and type(input.event) == 'function' then
    pcall(input.event, 'steering', 0, 1)
    pcall(input.event, 'brake', 0, 1)
    pcall(input.event, 'throttle', 0, 1)
    pcall(input.event, 'parkingbrake', 0, 1)
  end
end

local function resetPath()
  lastPath, lastMap, lastVersion, lastSpeed, lastAggression, lastMode, lastAwareness, lastSpeedMode =
    nil, nil, nil, nil, nil, nil, nil, nil
  baseSpeed, baseSpeedMode, baseAggression = nil, nil, nil
  approachActive, curveActive = false, false
  stuckTimer, stuckAnchorPos, escapeElapsed, sigWaitSince = 0, nil, 0, nil
  passShift, passShiftUntil = 0, -math.huge
  passLaneW, reapplyPassDist, reapplyPassShift = 3.7, 40.0, false
  if escapePhase then
    escapePhase = nil
    clearEscapeInputs()
  end
  if beamngEarth_staticObstacles then beamngEarth_staticObstacles.reset() end
  lastBypass = false
end

function M.reset()
  resetPath()
  if beamngEarth_oncomingPass then beamngEarth_oncomingPass.reset() end
  if beamngEarth_maneuverClearance then beamngEarth_maneuverClearance.onReset() end
end
M.onReset = M.reset
M.onExtensionUnloaded = M.reset

-- A remaining suffix of the old path followed by new nodes. setPath appends ONLY when its first node is the
-- old path's last node. Identical remaining paths need no command; forks, loops and shorter endpoints restart.
function M.extension(old, new)
  if not old or #old == 0 or #new == 0 then return nil end
  local start, seen = nil, {}
  for i, id in ipairs(old) do
    if seen[id] then return nil end
    seen[id] = true
    if id == new[1] then start = i end
  end
  if not start then return nil end
  local oldNodes = seen
  seen = {}
  for _, id in ipairs(new) do
    if seen[id] then return nil end
    seen[id] = true
  end
  local overlap = #old - start + 1
  if #new < overlap then return nil end
  for i = 1, overlap do if new[i] ~= old[start + i - 1] then return nil end end
  for i = overlap + 1, #new do if oldNodes[new[i]] then return nil end end
  local suffix = {}
  for i = overlap, #new do suffix[#suffix + 1] = new[i] end
  return suffix
end

-- Return the longest connected drivable prefix of `ids` present in `md.graph`,
-- plus a boolean indicating whether any trailing tail nodes were unavailable yet.
function M.validPrefix(ids, md)
  if not md or not md.graph or type(ids) ~= 'table' or #ids == 0 then return {}, true end
  local out = {}
  for i, id in ipairs(ids) do
    if not md.graph[id] then return out, true end
    if i > 1 then
      local from = ids[i - 1]
      local e = md.graph[from] and md.graph[from][id]
      if not e or (e.oneWay and e.inNode ~= nil and e.inNode ~= from) then return out, true end
    end
    out[#out + 1] = id
  end
  return out, false
end

local function finite(x) return type(x) == 'number' and x == x and x ~= math.huge and x ~= -math.huge end
local function clamp(x, a, b) return math.max(a, math.min(b, x)) end

-- Pure curvature and ramp speed preview along upcoming waypoints.
-- Returns a safe ceiling (m/s) when sharp corners or slower ramps warrant slowing down ahead, else nil.
function M.curveSpeedCap(ids, md, pos, speed, aggression, mode, curSpeed, dir)
  if not md or not md.positions or type(ids) ~= 'table' or #ids < 2 then return nil end
  local p1 = md.positions[ids[1]]
  local p2 = md.positions[ids[2]]
  local startIdx = 1
  local distAlong = 0
  local onFirstSeg = false
  if pos and p1 then
    local dx0, dy0 = (p1.x or 0) - (pos.x or 0), (p1.y or 0) - (pos.y or 0)
    distAlong = math.max(0, math.sqrt(dx0 * dx0 + dy0 * dy0) - 4)
    if p2 then
      local sx, sy = (p2.x or 0) - (p1.x or 0), (p2.y or 0) - (p1.y or 0)
      local s2 = sx * sx + sy * sy
      if s2 > 1e-4 then
        local t = ((pos.x - p1.x) * sx + (pos.y - p1.y) * sy) / s2
        if t > 0 and t < 1 and #ids >= 3 then
          distAlong = math.max(0, (1 - math.min(1, t)) * math.sqrt(s2))
          onFirstSeg = true
        end
      end
    end
  end
  local refV = math.max(tonumber(curSpeed) or 0, tonumber(speed) or 25)
  local lookM = math.max(95, refV * refV / 6.5 + 50)
  local racing = mode == 'race'
  local latG = (racing or (tonumber(aggression) or 0.42) >= 0.60) and 5.4 or 4.1
  local bestCap = math.huge
  local curEdge = md.graph and md.graph[ids[startIdx]] and md.graph[ids[startIdx]][ids[startIdx + 1]]
  local curLimit = curEdge and finite(curEdge.speedLimit) and curEdge.speedLimit or nil

  local function narrowRoadCap(edge, nodeId)
    if not edge then return nil end
    local lim = finite(edge.speedLimit) and edge.speedLimit or nil
    if not lim or lim <= 0 or lim > 18.5 then return nil end
    local r = (finite(edge.inRadius) and edge.inRadius) or (nodeId and md.radius and md.radius[nodeId]) or nil
    if edge.oneWay == false or (r and r <= 3.5) then
      return math.max(lim * (racing and 1.45 or 1.35), 22.0)
    end
    return nil
  end

  if refV > 24.5 then
    local curNarrow = narrowRoadCap(curEdge, ids[startIdx])
    if curNarrow and curNarrow < bestCap then bestCap = curNarrow end
  end

  local function evalTurn(d1x, d1y, L1, d2x, d2y, L2, a, b, c, dVertex)
    if dVertex > lookM or L1 <= 0.5 or L2 <= 0.5 then return end
    local cosA = clamp((d1x * d2x + d1y * d2y) / (L1 * L2), -1, 1)
    local theta = math.acos(cosA)
    if theta > 0.10 then
      local vCorner
      if a and b and c then
        local s13x, s13y = c.x - a.x, c.y - a.y
        local L13 = math.sqrt(s13x * s13x + s13y * s13y)
        local area2 = math.abs(d1x * d2y - d1y * d2x)
        local R = area2 > 1e-3 and ((L1 * L2 * L13) / (2 * area2)) or math.huge
        vCorner = math.sqrt(math.max(16, latG * R))
      else
        local R = math.min(L1, L2) / math.max(0.05, math.tan(theta * 0.5))
        vCorner = math.sqrt(math.max(16, latG * R))
      end
      if theta >= 1.20 then
        vCorner = math.min(vCorner, 9.5)
      elseif theta >= 0.85 then
        vCorner = math.min(vCorner, 13.5)
      elseif theta >= 0.52 then
        vCorner = math.min(vCorner, 20.0)
      end
      vCorner = math.max(6.0, vCorner)
      local vEntry = math.sqrt(vCorner * vCorner + 2 * 4.0 * math.max(0, dVertex - 6))
      if vEntry < bestCap then bestCap = vEntry end
    end
  end

  local function evalRamp(edge, dEdge, nodeId)
    local nextLimit = edge and finite(edge.speedLimit) and edge.speedLimit or nil
    if nextLimit and nextLimit > 0 and nextLimit < 18 and dEdge <= lookM
       and (not curLimit or curLimit >= 18 or nextLimit < curLimit - 3.0) then
      local rampTarget = math.max(nextLimit * (racing and 1.35 or 1.20), 8.0)
      local vRamp = math.sqrt(rampTarget * rampTarget + 2 * 4.0 * math.max(0, dEdge - 8))
      if vRamp < bestCap then bestCap = vRamp end
    end
    if refV > 24.5 and dEdge <= lookM then
      local nCap = narrowRoadCap(edge, nodeId)
      if nCap then
        local vNarrow = math.sqrt(nCap * nCap + 2 * 4.0 * math.max(0, dEdge - 8))
        if vNarrow < bestCap then bestCap = vNarrow end
      end
    end
  end

  -- Check heading vs first segment only when approaching a corner >= 12m out, avoiding lane-offset false turns.
  if pos and p1 and p2 then
    local to1x, to1y = p1.x - pos.x, p1.y - pos.y
    local L0 = math.sqrt(to1x * to1x + to1y * to1y)
    local n12x, n12y = p2.x - p1.x, p2.y - p1.y
    local L12 = math.sqrt(n12x * n12x + n12y * n12y)
    if dir and L0 >= 12.0 and L12 > 0.5 and (to1x * dir.x + to1y * dir.y) > 0 then
      local fl = math.sqrt((dir.x or 0)^2 + (dir.y or 0)^2)
      if fl > 0.1 then
        local cosH = clamp((dir.x * n12x + dir.y * n12y) / (fl * L12), -1, 1)
        if math.acos(cosH) > 0.40 then
          evalTurn(dir.x / fl * 20, dir.y / fl * 20, 20, n12x, n12y, L12, nil, nil, nil, distAlong)
        end
        evalRamp(curEdge, distAlong, ids[startIdx])
      end
    end
  end

  local function chordBack(idx, minSpan)
    local b = md.positions[ids[idx]]
    local j = idx - 1
    while j >= 1 do
      local a = md.positions[ids[j]]
      if not a then break end
      local dx, dy = b.x - a.x, b.y - a.y
      if math.sqrt(dx * dx + dy * dy) >= minSpan or j == 1 then return a end
      j = j - 1
    end
    return md.positions[ids[idx - 1]]
  end

  local function chordFwd(idx, minSpan)
    local b = md.positions[ids[idx]]
    local j = idx + 1
    while j <= #ids do
      local c = md.positions[ids[j]]
      if not c then break end
      local dx, dy = c.x - b.x, c.y - b.y
      if math.sqrt(dx * dx + dy * dy) >= minSpan or j == #ids then return c end
      j = j + 1
    end
    return md.positions[ids[idx + 1]]
  end

  for k = startIdx + 1, #ids - 1 do
    local a0 = md.positions[ids[k - 1]]
    local b = md.positions[ids[k]]
    local c0 = md.positions[ids[k + 1]]
    if not (a0 and b and c0) then break end
    local l1Raw = math.sqrt((b.x - a0.x)^2 + (b.y - a0.y)^2)
    local l2Raw = math.sqrt((c0.x - b.x)^2 + (c0.y - b.y)^2)
    if k > startIdx + 1 or (not onFirstSeg and pos and p1 and (p1.x - pos.x)^2 + (p1.y - pos.y)^2 >= 4) then
      distAlong = distAlong + l1Raw
    end
    if distAlong > lookM then break end
    local a = (l1Raw < 16 or l2Raw < 16) and chordBack(k, 16) or a0
    local c = (l1Raw < 16 or l2Raw < 16) and chordFwd(k, 16) or c0
    if a and c then
      local d1x, d1y = b.x - a.x, b.y - a.y
      local d2x, d2y = c.x - b.x, c.y - b.y
      local L1 = math.sqrt(d1x * d1x + d1y * d1y)
      local L2 = math.sqrt(d2x * d2x + d2y * d2y)
      evalTurn(d1x, d1y, L1, d2x, d2y, L2, a, b, c, distAlong)
    end
    local nextEdge = md.graph and md.graph[ids[k]] and md.graph[ids[k]][ids[k + 1]]
    evalRamp(nextEdge, distAlong, ids[k])
  end

  if bestCap == math.huge then return nil end
  if finite(speed) and bestCap >= speed - 0.5 then return nil end
  if not finite(speed) and not racing and curLimit and bestCap >= curLimit - 0.5 then return nil end
  if not finite(speed) and racing and bestCap >= 55 then return nil end
  return math.floor(bestCap * 10 + 0.5) / 10
end

local function segHalfWidth(md, fromId, toId)
  local edge = md and md.graph and md.graph[fromId] and md.graph[fromId][toId]
  local ra, rb
  if edge then
    ra, rb = edge.inRadius, edge.outRadius
    if edge.inNode == toId then ra, rb = rb, ra end
  end
  ra = ra or (md and md.radius and md.radius[fromId]) or 8
  rb = rb or (md and md.radius and md.radius[toId]) or 8
  return math.min(ra, rb)
end

local function buildOffsetPoly(ids, md, pos, maxLen, shiftOverride)
  if not (md and md.positions and type(ids) == 'table' and #ids >= 2) then return nil, 0 end
  local p1, p2 = md.positions[ids[1]], md.positions[ids[2]]
  if not (p1 and p2) then return nil, 0 end
  local dx0, dy0 = (p2.x or 0) - (p1.x or 0), (p2.y or 0) - (p1.y or 0)
  local l0 = math.sqrt(dx0 * dx0 + dy0 * dy0)
  if l0 < 1e-3 then return nil, 0 end
  local ux, uy = dx0 / l0, dy0 / l0
  local rx, ry = uy, -ux
  local egoLat = (pos and ((pos.x - p1.x) * rx + (pos.y - p1.y) * ry) or 0) + (tonumber(shiftOverride) or 0)
  local poly = {}
  local cum = 0
  local function pushPt(x, y, z)
    if #poly > 0 then
      local prev = poly[#poly]
      local seg = math.sqrt((x - prev.x)^2 + (y - prev.y)^2)
      if seg < 0.25 then return end
      cum = cum + seg
    end
    poly[#poly + 1] = { x = x, y = y, z = z, cum = cum }
  end
  local t0 = pos and (((pos.x - p1.x) * ux + (pos.y - p1.y) * uy) / l0) or 0
  if pos and t0 > 0 and t0 < 1 then
    local r0 = math.max(1.5, segHalfWidth(md, ids[1], ids[2]))
    local l0clamped = clamp(egoLat, -math.max(0, r0 - 1.0), math.max(0, r0 - 1.0))
    local bx, by = p1.x + t0 * dx0, p1.y + t0 * dy0
    pushPt(bx + rx * l0clamped, by + ry * l0clamped, (p1.z or 0) + t0 * ((p2.z or 0) - (p1.z or 0)))
  end
  for i = 1, #ids do
    if i == 1 and #poly > 0 then
      -- already projected past ids[1]
    else
      local pi = md.positions[ids[i]]
      if not pi then break end
      local fx, fy, nLinks = 0, 0, 0
      if i < #ids and md.positions[ids[i + 1]] then
        local q = md.positions[ids[i + 1]]
        local sx, sy = q.x - pi.x, q.y - pi.y
        local sl = math.sqrt(sx * sx + sy * sy)
        if sl > 1e-3 then fx, fy, nLinks = fx + sx / sl, fy + sy / sl, nLinks + 1 end
      end
      if i > 1 and md.positions[ids[i - 1]] then
        local prevNode = md.positions[ids[i - 1]]
        local sx, sy = pi.x - prevNode.x, pi.y - prevNode.y
        local sl = math.sqrt(sx * sx + sy * sy)
        if sl > 1e-3 then fx, fy, nLinks = fx + sx / sl, fy + sy / sl, nLinks + 1 end
      end
      local fl = math.sqrt(fx * fx + fy * fy)
      local nrx, nry = rx, ry
      if nLinks > 0 and fl > 1e-3 then nrx, nry = fy / fl, -fx / fl end
      local ri = (i < #ids) and segHalfWidth(md, ids[i], ids[i + 1]) or segHalfWidth(md, ids[i - 1], ids[i])
      local lat = clamp(egoLat, -math.max(0, ri - 1.0), math.max(0, ri - 1.0))
      pushPt(pi.x + nrx * lat, pi.y + nry * lat, pi.z or (pos and pos.z or 0))
      if cum >= maxLen then break end
    end
  end
  return poly, egoLat
end

local function polyPointAt(poly, dTarget)
  for i = 1, #poly - 1 do
    local a, b = poly[i], poly[i + 1]
    if b.cum >= dTarget and b.cum > a.cum then
      local f = clamp((dTarget - a.cum) / (b.cum - a.cum), 0, 1)
      return a.x + f * (b.x - a.x), a.y + f * (b.y - a.y), (a.z or 0) + f * ((b.z or 0) - (a.z or 0))
    end
  end
  return nil
end

local function applyStoredPassShift()
  if lastBypass or passShift == 0 or gfxClock > passShiftUntil then
    reapplyPassShift = false
    return true
  end
  if not (ai and type(ai.laneChange) == 'function' and type(ai.getCurrentRoute) == 'function') then
    return false
  end
  local r = ai.getCurrentRoute()
  local p = r and r.plan
  if not p or (p.planCount or 0) < 2 then return false end
  local dist = math.max(18.0, reapplyPassDist or 40.0)
  pcall(ai.laneChange, nil, dist, passShift)
  local hb = math.max((passLaneW or 3.7) * 0.52, 1.55)
  local lockAt = math.max(12.0, dist * 0.75)
  local cd = 0
  for i = 2, (p.planCount or 0) do
    local prev = p[i - 1]
    cd = cd + ((prev and prev.length) or 0)
    local n = p[i]
    if n and n.lateralXnorm then
      local x = n.lateralXnorm
      if n.halfWidth then
        local lim = math.max(0.5, n.halfWidth - 1.05)
        if x < -lim then x = -lim elseif x > lim then x = lim end
      end
      n.lateralXnorm = x
      if n.posOrig and n.normal and n.pos and n.pos.setAddScaled then
        n.pos:setAddScaled(n.posOrig, n.normal, x)
      end
      if cd >= lockAt and n.halfWidth then
        local rl = n.rangeLeft and ((n.rangeLeft * 2 - 1) * n.halfWidth) or -n.halfWidth
        local rr = n.rangeRight and ((n.rangeRight * 2 - 1) * n.halfWidth) or n.halfWidth
        n.laneLimLeft = math.max(rl, math.min(rr - 0.5, x - hb))
        n.laneLimRight = math.min(rr, math.max(n.laneLimLeft + 0.5, x + hb))
      end
    end
  end
  reapplyPassShift = false
  return true
end

function M.setPassShift(shift, ttl, laneW, dist)
  local s = tonumber(shift) or 0
  if math.abs(s) < 0.25 then
    passShift, passShiftUntil, reapplyPassShift = 0, -math.huge, false
  else
    passShift = s
    passShiftUntil = gfxClock + (tonumber(ttl) or 6.0)
    passLaneW = tonumber(laneW) or 3.7
    reapplyPassDist = tonumber(dist) or 40.0
  end
end

-- Long-range dynamic lead-vehicle braking + physical step/drop/barrier guard along the ego lane.
function M.forwardHazardCap(ids, md, pos, dir, curSpeed, objects, meId, centerFn, surfaceFn, rayFn)
  if lastBypass or not pos or type(ids) ~= 'table' or #ids == 0 then return nil end
  local activeShift = (passShift ~= 0 and gfxClock <= passShiftUntil) and passShift or 0
  local refV = math.max(tonumber(curSpeed) or 0, 8)
  local lookM = math.min(220, math.max(50, refV * refV / 5.5 + refV * 1.2 + 16))
  local fl = dir and math.sqrt((dir.x or 0)^2 + (dir.y or 0)^2) or 0
  local fx, fy = (fl > 1e-4) and (dir.x / fl) or 0, (fl > 1e-4) and (dir.y / fl) or 0
  local poly = buildOffsetPoly(ids, md, pos, lookM + 10, activeShift)
  local bestCap = math.huge

  if type(objects) == 'table' then
    for id, o in pairs(objects) do
      if tonumber(id) ~= meId and o and o.vel then
        local ox, oy, oz
        if type(centerFn) == 'function' then ox, oy, oz = centerFn(id) end
        if not ox and o.pos then ox, oy, oz = o.pos.x, o.pos.y, o.pos.z end
        if finite(ox) and finite(oy) and math.abs((oz or pos.z) - pos.z) <= 3.3 then
          local bestDist, tx, ty, isAheadRay, perpRay = nil, fx, fy, false, math.huge
          local rayReach = (activeShift ~= 0 and (tonumber(curSpeed) or 0) <= 6.0) and 4.5 or math.min(85, lookM)
          local dx, dy = ox - pos.x, oy - pos.y
          local egoDistSq = dx * dx + dy * dy
          local egoAhead = (fl > 1e-4) and (dx * fx + dy * fy) or nil
          if fl > 1e-4 then
            local perp = math.abs(dx * fy - dy * fx)
            if egoAhead > 1.8 and egoAhead <= rayReach and perp < 2.05 then
              bestDist, tx, ty, isAheadRay, perpRay = egoAhead, fx, fy, true, perp
            end
          end
          if not (egoAhead and egoAhead <= 0.5 and egoDistSq < 25 * 25) and poly and #poly >= 2 then
            for i = 1, #poly - 1 do
              local a, b = poly[i], poly[i + 1]
              local sx, sy = b.x - a.x, b.y - a.y
              local sl = math.sqrt(sx * sx + sy * sy)
              if sl > 1e-3 then
                local ux, uy = sx / sl, sy / sl
                local vx, vy = ox - a.x, oy - a.y
                local proj = vx * ux + vy * uy
                if proj >= -2.0 and proj <= sl + 2.0 then
                  local f = clamp(proj, 0, sl)
                  local px, py = a.x + f * ux, a.y + f * uy
                  local laneErr = math.sqrt((ox - px)^2 + (oy - py)^2)
                  local along = a.cum + f
                  if laneErr < 2.10 and along > 2.0 and along <= lookM then
                    if not bestDist or along < bestDist then
                      bestDist, tx, ty = along, ux, uy
                    end
                  end
                end
              end
            end
          end
          if bestDist and (tx * tx + ty * ty) > 0.5 then
            local vAlong = (o.vel.x or 0) * tx + (o.vel.y or 0) * ty
            local useThreat = false
            local vLead = 0
            if vAlong < -2.0 then
              if isAheadRay and bestDist < 26 and perpRay < 1.85 then
                useThreat, vLead = true, 0
              end
            else
              vLead = math.max(0, vAlong)
              if vLead < refV - 1.0 or (bestDist < 12 and vLead < 1.5) then
                useThreat = true
              end
            end
            if useThreat then
              local followGap = 11.0 + vLead * 0.95
              local vSafe
              if bestDist <= followGap and vLead < 0.8 then
                vSafe = 0
              else
                local decel = (vLead < 2.0 and 2.8) or ((refV > 26 and vLead < refV - 6) and 2.8 or 3.4)
                vSafe = math.sqrt(vLead * vLead + 2 * decel * math.max(0, bestDist - followGap))
              end
              if vSafe < bestCap then bestCap = vSafe end
            end
          end
        end
      end
    end
  end

  if (tonumber(curSpeed) or 0) > 2.5 and type(surfaceFn) == 'function' and type(rayFn) == 'function' and poly and #poly >= 2 then
    local prevX, prevY = poly[1].x, poly[1].y
    local prevZ = surfaceFn(prevX, prevY, (pos.z or poly[1].z or 0) + 1.8)
    if finite(prevZ) and math.abs(prevZ - (pos.z or prevZ)) < 3.0 then
      local totalLen = math.min(85, lookM, poly[#poly].cum)
      local dAlong = 5.0
      while dAlong <= totalLen do
        local sx, sy = polyPointAt(poly, dAlong)
        if not sx then break end
        local zSurf = surfaceFn(sx, sy, prevZ + 1.8)
        local dHit = nil
        if not finite(zSurf) or (prevZ - zSurf) > 1.50 then
          dHit = math.max(0, dAlong - 5.0)
        elseif (zSurf - prevZ) > 1.35 then
          dHit = math.max(0, dAlong - 2.5)
        else
          local rx, ry, rz = sx - prevX, sy - prevY, zSurf - prevZ
          local segLen = math.sqrt(rx * rx + ry * ry + rz * rz)
          if segLen > 0.2 then
            local hit = rayFn(prevX, prevY, prevZ + 0.65, rx / segLen, ry / segLen, rz / segLen, segLen)
            if finite(hit) and hit >= 0 and hit < segLen - 0.15 then
              dHit = math.max(0, dAlong - 5.0 + hit)
            end
          end
        end
        if dHit then
          local vWall = (dHit <= 8.0) and 0 or math.sqrt(2 * 5.0 * math.max(0, dHit - 7.5))
          if vWall < bestCap then bestCap = vWall end
          break
        end
        prevX, prevY, prevZ = sx, sy, zSurf
        dAlong = dAlong + 5.0
      end
    end
  end

  if bestCap == math.huge then return nil end
  return math.floor(bestCap * 10 + 0.5) / 10
end

local function applyLive(speed, speedMode, aggression, awareness)
  if aggression ~= nil and ai.setAggression then ai.setAggression(aggression) end
  if ai.setSpeed then ai.setSpeed(speed) end
  if speedMode and ai.setSpeedMode then ai.setSpeedMode(speedMode) end
  if awareness ~= nil and ai.setParameters then ai.setParameters({ awarenessForceCoef = awareness }) end
  lastSpeed = speed
  if speedMode then lastSpeedMode = speedMode end
  if aggression ~= nil then lastAggression = aggression end
  if awareness ~= nil then lastAwareness = awareness end
end

function M.stop(mode)
  local wasRace = lastMode == 'race'
  local hadAwareness = lastAwareness
  M.reset()
  if ai.setRacing then ai.setRacing(false) end
  if (wasRace or hadAwareness ~= nil) and ai.setParameters then
    ai.setParameters({ awarenessForceCoef = 0.25 })
  end
  ai.setMode(mode or 'stop')
end

-- A streamed-route hold can resume the same manoeuvre. User cancellation,
-- physical recovery and arrival still discard it through reset/stop/arrive.
function M.hold()
  resetPath()
  if beamngEarth_oncomingPass then beamngEarth_oncomingPass.suspend() end
  if beamngEarth_maneuverClearance then beamngEarth_maneuverClearance.suspend() end
  ai.setMode('stop')
end

-- GE plans from the vehicle reference point; the stock AI drives from obj:getFrontPosition(). A queued restart
-- can therefore target a node already behind the AI. Drop only the passed prefix on its outgoing road.
M.SURFACE_DZ_M = 3.5
function M.forwardStart(ids, md, p, heading)
  if not md.positions then return ids end
  local first = 1
  local maxDz = M.SURFACE_DZ_M or 3.5
  while first < #ids do
    local a, b = md.positions[ids[first]], md.positions[ids[first + 1]]
    if not a or not b then break end
    local dx, dy = b.x - a.x, b.y - a.y
    local lengthSq = dx * dx + dy * dy
    if lengthSq < 1e-8 then break end
    if dx * heading.x + dy * heading.y <= 0.5 * math.sqrt(lengthSq) then break end
    local t = ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSq
    if t < 0 then break end
    local edge = md.graph[ids[first]][ids[first + 1]]
    local ra, rb = edge.inRadius, edge.outRadius
    if edge.inNode == ids[first + 1] then ra, rb = rb, ra end
    ra, rb = ra or (md.radius and md.radius[ids[first]]) or 8, rb or (md.radius and md.radius[ids[first + 1]]) or 8
    local reach = ra + math.min(1, t) * (rb - ra)
    local ex, ey = p.x - a.x - t * dx, p.y - a.y - t * dy
    if ex * ex + ey * ey > reach * reach or math.abs(p.z - a.z - t * (b.z - a.z)) > maxDz then break end
    first = first + 1
  end
  if first == 1 then return ids end
  local out = {}
  for i = first, #ids do out[#out + 1] = ids[i] end
  return out
end

-- Use the stock speed planner to brake before the real destination. A user speed setting is a ceiling
-- here: 'set' otherwise overrides the planner's stopping profile, even at the end of the road.
function M.approach(distance)
  if ai.mode ~= 'manual' then return end
  approachActive = true
  if (lastSpeed or lastSpeedMode == 'off') and ai.setSpeedMode then ai.setSpeedMode('limit') end
  if ai.setStopPoint then ai.setStopPoint(nil, math.max(0, distance - 5)) end
end

function M.arrive()
  M.reset()
  -- Discard the finished target so stop mode cannot turn back toward it after an overshoot. Entering
  -- manual also enables the stock update callback if an earlier local-path stop already disabled it.
  ai.setMode('manual')
  ai.setMode('stop') -- service brakes first; the stock controller applies the parking brake at rest
end

-- Push speed / aggression / avoidance onto the active manual plan. No path rebuild.
function M.tune(speed, speedMode, aggression, awareness)
  if ai.mode ~= 'manual' or not lastPath or not (ai.setSpeed and ai.setSpeedMode and ai.setAggression) then
    return 'idle'
  end
  baseSpeed, baseSpeedMode = speed, speedMode or baseSpeedMode
  if aggression ~= nil then baseAggression = aggression end
  curveActive = false
  applyLive(speed, speedMode, aggression, awareness)
  return 'tuned'
end

local function forwardTrafficBlocking(md, p, dir)
  if not (mapmgr and type(mapmgr.getObjects) == 'function' and obj and obj.getObjectCenterPositionXYZ) then
    return false
  end
  local objects = mapmgr.getObjects()
  if type(objects) ~= 'table' then return false end
  local meId = obj.getId and obj:getId() or -1
  local fl = math.sqrt((dir.x or 0)^2 + (dir.y or 0)^2)
  if fl < 1e-4 then return false end
  local fx, fy = dir.x / fl, dir.y / fl
  for id, o in pairs(objects) do
    if tonumber(id) ~= meId and o and o.vel then
      local ox, oy, oz = obj:getObjectCenterPositionXYZ(id)
      if ox then
        local dx, dy, dz = ox - p.x, oy - p.y, (oz or p.z) - p.z
        local ahead = dx * fx + dy * fy
        local side = math.abs(dx * fy - dy * fx)
        if ahead > 1 and ahead < 16 and side < 2.8 and math.abs(dz) < 3.5 then
          local sp = math.sqrt((o.vel.x or 0)^2 + (o.vel.y or 0)^2)
          if sp < 1.2 then return true end
        end
      end
    end
  end
  return false
end

local function pickEscapeSteer(md, p, dir)
  local retrying = (gfxClock - lastSelfRecAt) <= 45.0
  local alt = (M.selfRecoveries % 2 == 0) and 0.40 or -0.40
  if not (md and md.positions and lastPath and #lastPath >= 1 and dir) then return alt end
  local targetPos = md.positions[lastPath[1]] or (lastPath[2] and md.positions[lastPath[2]])
  if not targetPos then return alt end
  local tx, ty = targetPos.x - p.x, targetPos.y - p.y
  local tl = math.sqrt(tx * tx + ty * ty)
  local fl = math.sqrt((dir.x or 0)^2 + (dir.y or 0)^2)
  if tl < 0.5 or fl < 0.5 then return retrying and alt or 0 end
  local cross = (dir.x / fl) * (ty / tl) - (dir.y / fl) * (tx / tl)
  if math.abs(cross) < 0.35 then return retrying and alt or 0 end
  return cross > 0 and 0.42 or -0.42
end

local function hasNearbyTrafficBox(p, dir, minAhead, maxAhead, maxPerp)
  if not (mapmgr and type(mapmgr.getObjects) == 'function' and p and dir) then return false end
  local objects = mapmgr.getObjects()
  if type(objects) ~= 'table' then return false end
  local meId = obj and obj.getId and obj:getId() or -1
  local fl = math.sqrt((dir.x or 0)^2 + (dir.y or 0)^2)
  if fl < 1e-4 then return false end
  local fx, fy = dir.x / fl, dir.y / fl
  for id, o in pairs(objects) do
    if tonumber(id) ~= meId and type(o) == 'table' then
      local ox, oy, oz
      if obj and obj.getObjectCenterPositionXYZ then ox, oy, oz = obj:getObjectCenterPositionXYZ(id) end
      if not ox and o.pos then ox, oy, oz = o.pos.x, o.pos.y, o.pos.z end
      if finite(ox) and finite(oy) then
        local dx, dy, dz = ox - p.x, oy - p.y, (oz or p.z) - p.z
        local ahead = dx * fx + dy * fy
        local perp = math.abs(dx * fy - dy * fx)
        if ahead > minAhead and ahead < maxAhead and perp < maxPerp and math.abs(dz) < 3.2 then
          return true
        end
      end
    end
  end
  return false
end

local function rearTrafficBlocked(p, dir)
  return hasNearbyTrafficBox(p, dir, -7.5, -0.8, 2.2)
end

local function flankTrafficNear(p, dir)
  return hasNearbyTrafficBox(p, dir, -7.5, 2.5, 4.8)
end

function M.updateGFX(dt)
  dt = tonumber(dt) or 0
  if dt <= 0 or dt > 0.5 then dt = 0.02 end
  gfxClock = gfxClock + dt

  if escapePhase then
    escapeElapsed = escapeElapsed + dt
    if escapePhase == 'reverse' then
      local blockedBehind = false
      if obj and obj.getPosition and obj.getDirectionVector then
        local p, dir = obj:getPosition(), obj:getDirectionVector()
        if rearTrafficBlocked(p, dir) then blockedBehind = true end
        if not blockedBehind and obj.castRayStatic then
          local d = obj:castRayStatic(vec3(p.x, p.y, p.z + 0.6), vec3(-dir.x, -dir.y, 0), 2.5)
          if finite(d) and d > 0 and d < 1.6 then blockedBehind = true end
        end
      end
      if escapeElapsed >= M.ESCAPE_REV_S or blockedBehind then
        escapePhase, escapeElapsed = 'settle', 0
        clearEscapeInputs()
        if input and type(input.event) == 'function' then
          pcall(input.event, 'parkingbrake', 1, 1)
        end
      else
        if input and type(input.event) == 'function' then
          pcall(input.event, 'steering', escapeSteer, 1)
          pcall(input.event, 'brake', 0.70, 1)
          pcall(input.event, 'throttle', 0, 1)
          pcall(input.event, 'parkingbrake', 0, 1)
        end
      end
      return
    elseif escapePhase == 'settle' then
      if escapeElapsed >= M.ESCAPE_SETTLE_S then
        escapePhase, escapeElapsed = nil, 0
        clearEscapeInputs()
        M.selfRecoveries = M.selfRecoveries + 1
        lastSelfRecAt = gfxClock
        escapeCooldownUntil = gfxClock + M.ESCAPE_COOLDOWN_S
        stuckTimer, stuckAnchorPos = 0, nil
        notifyGeRecovery(false)
        if lastPath and #lastPath >= 1 then
          M.drive(lastPath, lastVersion, true, baseSpeed, baseAggression, lastMode, lastAwareness, baseSpeedMode)
        end
      elseif input and type(input.event) == 'function' then
        pcall(input.event, 'parkingbrake', 1, 1)
      end
      return
    end
  end

  if ai.mode ~= 'manual' or not lastPath or #lastPath < 1 or lastBypass or approachActive then
    stuckTimer, stuckAnchorPos = 0, nil
    lastStuckReason = (ai.mode ~= 'manual' and ('ai:' .. tostring(ai.mode))) or (lastBypass and 'bypass') or (approachActive and 'approach') or 'nopath'
    return
  end
  if reapplyPassShift then applyStoredPassShift() end

  local obs = beamngEarth_staticObstacles and beamngEarth_staticObstacles.status and beamngEarth_staticObstacles.status()
  local rawSig = obs and (obs.waitingForSignal == true
    or obs.phase == 'signal'
    or obs.reason == 'red light'
    or obs.reason == 'stop sign'
    or (obs.signal and finite(obs.signal.cap) and obs.signal.cap < 0.5))
  if rawSig then sigWaitSince = sigWaitSince or gfxClock else sigWaitSince = nil end
  local sigWait = rawSig and (gfxClock - sigWaitSince) <= 150.0
  local gapWait = obs and obs.reason == 'surface gap'

  if obj and obj.getVelocity and obj.getPosition and obj.getDirectionVector then
    local v = obj:getVelocity()
    local sp = v and math.sqrt((v.x or 0)^2 + (v.y or 0)^2) or 0
    local p = obj:getPosition()
    local moved = false
    if stuckAnchorPos and p then
      local dx, dy = (p.x or 0) - stuckAnchorPos.x, (p.y or 0) - stuckAnchorPos.y
      if dx * dx + dy * dy >= M.STUCK_DIST_M * M.STUCK_DIST_M then moved = true end
    end
    if sp >= M.STUCK_SPEED_MS or moved or sigWait or gapWait or gfxClock < escapeCooldownUntil then
      stuckTimer = 0
      stuckAnchorPos = p and { x = p.x, y = p.y } or nil
      lastStuckReason = (sigWait and 'sigWait') or (gapWait and 'gapWait') or (gfxClock < escapeCooldownUntil and 'cooldown') or 'moving'
    else
      stuckAnchorPos = stuckAnchorPos or (p and { x = p.x, y = p.y })
      stuckTimer = stuckTimer + dt
      local dir = obj:getDirectionVector()
      local fwdBlk = forwardTrafficBlocking(lastMap, p, dir)
      local limitS = fwdBlk and M.TRAFFIC_WAIT_S or M.STUCK_WAIT_S
      lastStuckReason = fwdBlk and 'wait_fwd_traffic' or 'wait_wedged'
      if stuckTimer >= limitS then
        if rearTrafficBlocked(p, dir) then
          stuckTimer = (limitS > 10.0) and math.max(0, limitS - 4.0) or 0
          lastStuckReason = 'rear_blocked'
        else
          escapeSteer = flankTrafficNear(p, dir) and 0 or pickEscapeSteer(lastMap, p, dir)
          escapePhase, escapeElapsed, stuckTimer = 'reverse', 0, 0
          notifyGeRecovery(true)
          ai.setMode('disabled')
          if controller and controller.mainController and controller.mainController.setGearboxMode then
            pcall(controller.mainController.setGearboxMode, 'arcade')
          end
          return
        end
      end
    end
  end

  if gfxClock - lastCurveAt < M.CURVE_SAMPLE_S then return end
  lastCurveAt = gfxClock
  local p = obj and obj.getPosition and obj:getPosition() or nil
  local dir = obj and obj.getDirectionVector and obj:getDirectionVector() or nil
  local v = obj and obj.getVelocity and obj:getVelocity() or nil
  local sp = v and math.sqrt((v.x or 0)^2 + (v.y or 0)^2) or 0
  local md = lastMap or mapmgr.mapData
  local curveCap = M.curveSpeedCap(lastPath, md, p, baseSpeed, baseAggression, lastMode, sp, dir)
  local objects = mapmgr and type(mapmgr.getObjects) == 'function' and mapmgr.getObjects() or nil
  local meId = obj and obj.getId and obj:getId() or -1
  local centerFn = (obj and obj.getObjectCenterPositionXYZ) and function(oid) return obj:getObjectCenterPositionXYZ(oid) end or nil
  local surfaceFn = (obj and obj.getSurfaceHeightBelow) and function(x, y, z) return obj:getSurfaceHeightBelow(vec3(x, y, z)) end or nil
  local rayFn = (obj and obj.castRayStatic) and function(x, y, z, dx, dy, dz, d) return obj:castRayStatic(vec3(x, y, z), vec3(dx, dy, dz), d) end or nil
  local hazCap = M.forwardHazardCap(lastPath, md, p, dir, sp, objects, meId, centerFn, surfaceFn, rayFn)
  if hazCap and finite(baseSpeed) and hazCap >= baseSpeed - 0.3 and hazCap > 0.1 then hazCap = nil end
  local cap = (curveCap and hazCap) and math.min(curveCap, hazCap) or (curveCap or hazCap)
  local obsHoldCap = obs and obs.holding and finite(obs.speedCap) and obs.speedCap or nil
  lastCurveCap, lastHazCap, lastObsHoldCap = curveCap, hazCap, obsHoldCap
  if cap and obsHoldCap and obsHoldCap <= cap then
    -- StaticObstacles/signals already enforces a tighter ceiling; keep its policy untouched.
    return
  end
  if cap and (not obsHoldCap or cap < obsHoldCap) then
    if ai.setSpeedMode and ai.setSpeed then
      ai.setSpeedMode('limit')
      ai.setSpeed(cap)
      if ai.setAggression and (baseAggression or 0.42) > 0.46 then ai.setAggression(0.46) end
      curveActive = true
    end
  elseif curveActive and not cap and not obsHoldCap then
    curveActive = false
    if ai.setSpeed and ai.setSpeedMode then
      ai.setSpeed(baseSpeed)
      if baseSpeedMode then ai.setSpeedMode(baseSpeedMode) end
      if ai.setAggression and baseAggression ~= nil then ai.setAggression(baseAggression) end
    end
  end
end

function M.status()
  return {
    active = lastPath ~= nil and ai.mode == 'manual',
    aiMode = ai.mode,
    curveActive = curveActive,
    escaping = escapePhase ~= nil,
    escapePhase = escapePhase,
    selfRecoveries = M.selfRecoveries,
    stuckTimer = math.floor((stuckTimer or 0) * 10 + 0.5) / 10,
    stuckReason = lastStuckReason,
    curveCap = lastCurveCap,
    hazCap = lastHazCap,
    obsHoldCap = lastObsHoldCap,
    driveAct = lastDriveAct,
    driveN = lastDriveN,
    baseSpeed = baseSpeed,
    baseSpeedMode = baseSpeedMode,
  }
end

function M.drive(ids, version, force, speed, aggression, mode, awareness, speedMode)
  if escapePhase then lastDriveAct = 'escaping'; return 'escaping' end
  local md = mapmgr.mapData
  local prefix, incomplete = M.validPrefix(ids, md)
  if #prefix == 0 or (#ids >= 2 and #prefix < 2) then
    lastDriveAct, lastDriveN = 'wait_prefix', #prefix
    M.hold()
    mapmgr.requestMap()
    return 'waiting'
  end
  if incomplete then
    mapmgr.requestMap()
    ids = prefix
  end
  if obj and obj.getFrontPosition and obj.getPosition and obj.getDirectionVector then
    local front, ref = obj:getFrontPosition(), obj:getPosition()
    ids = M.forwardStart(ids, md, { x = front.x, y = front.y, z = ref.z }, obj:getDirectionVector())
    if incomplete and #ids < 2 then
      lastDriveAct, lastDriveN = 'wait_fwd', #ids
      M.hold()
      return 'waiting'
    end
  end
  local bypass = beamngEarth_oncomingPass and beamngEarth_oncomingPass.offLane() or false
  local racing = mode == 'race'
  if racing and aggression == nil then aggression = 0.72 end
  -- BeamNG ai.lua: 'limit' caps routeSpeed and still uses curve physics (vx_possible_next).
  -- 'set' forces routeSpeed on every node. A bare speed number keeps the old 'set' contract.
  if speedMode == nil then
    speedMode = (speed and 'set') or (racing and 'off' or 'legal')
  end
  baseSpeed, baseSpeedMode, baseAggression = speed, speedMode, aggression
  approachActive = false
  local appliedAwareness = awareness
  if appliedAwareness == nil and (racing or lastMode == 'race') then
    appliedAwareness = racing and 0.55 or 0.25
  end
  local sameGraph = not force and bypass == lastBypass and ai.mode == 'manual' and md == lastMap and version == lastVersion
  local suffix = sameGraph and M.extension(lastPath, ids) or nil
  local paramsSame = speed == lastSpeed and aggression == lastAggression and mode == lastMode
    and speedMode == lastSpeedMode and appliedAwareness == lastAwareness
  -- In-place only when the vehicle AI exposes the setters. Older callers (and the handoff test's mock)
  -- still restart so a speed change is applied through driveUsingPath.
  local canLive = suffix and ai.setSpeed and ai.setSpeedMode and ai.setAggression
  local action
  if suffix and (paramsSame or canLive) then
    if not paramsSame then
      applyLive(speed, speedMode, aggression, appliedAwareness)
      action = 'tune'
    end
    if #suffix > 1 then
      ai.setPath(suffix)
      action = action or 'extend'
    else
      action = action or 'keep'
    end
  else
    -- In BeamNG 0.40, explicit path input leaves ego.currentSegment empty. The first plan then aims at the
    -- road centre instead of the occupied lane. Waypoint input runs getPointNodePath and seeds that segment;
    -- every adjacent node remains a waypoint so the local route still follows the GPS's chosen turns.
    -- setRacing stays false so the 3D capsule avoidance loop keeps running.
    local hadActiveDrive = lastPath ~= nil
    if ai.setRacing then ai.setRacing(false) end
    curveActive = false
    local args = { wpTargetList = ids, driveInLane = 'on', avoidCars = 'on', aggression = aggression,
      routeSpeedMode = speedMode, routeSpeed = speed }
    if bypass then
      args.path = ids; args.wpTargetList = nil; args.driveInLane = 'off'
      args.routeSpeed = math.min(3, speed or 3); args.routeSpeedMode = 'limit'
    end
    ai.driveUsingPath(args)
    if appliedAwareness ~= nil and ai.setParameters then
      ai.setParameters({ awarenessForceCoef = appliedAwareness })
    end
    if not bypass and passShift ~= 0 and gfxClock <= passShiftUntil then
      reapplyPassShift = true
      applyStoredPassShift()
    else
      reapplyPassShift = false
    end
    lastCurveAt = -math.huge
    if not bypass and hadActiveDrive then
      local carryCap = (lastCurveCap and lastHazCap) and math.min(lastCurveCap, lastHazCap) or (lastCurveCap or lastHazCap)
      if carryCap and (not speed or carryCap < speed) and ai.setSpeedMode and ai.setSpeed then
        ai.setSpeedMode('limit')
        ai.setSpeed(carryCap)
        if ai.setAggression and (aggression or 0.42) > 0.46 then ai.setAggression(0.46) end
        curveActive = true
      end
    end
    action = 'start'
  end
  -- The engine may extend its own path table in place; retain an independent copy of the requested suffix.
  lastPath = {}
  for i, id in ipairs(ids) do lastPath[i] = id end
  lastMap, lastVersion, lastSpeed, lastAggression, lastMode = md, version, speed, aggression, mode
  lastAwareness, lastSpeedMode = appliedAwareness, speedMode
  lastDriveAct, lastDriveN = action, #ids
  if not beamngEarth_staticObstacles and extensions and extensions.load then
    extensions.load('beamngEarth_staticObstacles')
  end
  if beamngEarth_staticObstacles then beamngEarth_staticObstacles.bindPath(lastPath, md, action == 'start') end
  if beamngEarth_oncomingPass then beamngEarth_oncomingPass.bindPath(md, action == 'start') end
  lastBypass = bypass
  return action
end

return M
