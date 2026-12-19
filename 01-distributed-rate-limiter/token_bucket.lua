-- Atomic token bucket rate limiter for Redis.
-- Test it with redis-cli (capacity 100, refill 0.05 tokens/ms = 50/s, cost 1):
--   redis-cli --eval token_bucket.lua bucket:ak_9f3c , 100 0.05 1
-- Returns: { allowed (1 or 0), tokens left (floored) }
--
-- KEYS[1] = bucket key (use a hash tag like {ak_9f3c}:minute when one caller has several rules)
-- ARGV[1] = capacity        (max burst, in tokens)
-- ARGV[2] = refill per ms   (sustained rate; e.g. 50 tokens/s = 0.05 tokens/ms)
-- ARGV[3] = cost            (tokens this request costs; usually 1)

local capacity = tonumber(ARGV[1])
local rate     = tonumber(ARGV[2])
local cost     = tonumber(ARGV[3])

-- Use Redis server time so clock skew between gateways doesn't matter.
local t   = redis.call('TIME')
local now = t[1] * 1000 + math.floor(t[2] / 1000)

-- Load the bucket. A missing key is treated as a full bucket.
local d      = redis.call('HMGET', KEYS[1], 'tokens', 'ts')
local tokens = tonumber(d[1]) or capacity
local ts     = tonumber(d[2]) or now

-- Refill for the time elapsed since the last write, capped at capacity.
-- math.max(0, ...) guards against a timestamp that is somehow ahead of now.
tokens = math.min(capacity, tokens + math.max(0, now - ts) * rate)

local allowed = tokens >= cost

-- Write only when the request is allowed, so rejected requests are read-only.
-- Under a bot spike most checks are rejects; skipping those writes avoids
-- needless write and replication load on a shard that is already under attack.
if allowed then
  tokens = tokens - cost
  redis.call('HSET', KEYS[1], 'tokens', tokens, 'ts', now)
  -- Expire after the time it takes to refill a full bucket: a missing key is
  -- the same as a full one, so memory stays bounded to recently active keys.
  redis.call('PEXPIRE', KEYS[1], math.ceil(capacity / rate))
end

return { allowed and 1 or 0, math.floor(tokens) }
