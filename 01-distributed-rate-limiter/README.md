# 01 — Distributed Rate Limiters Explained (+ Interactive 3D Sim)

![Distributed Rate Limiter: shared token buckets in sharded Redis, local leases at the gateway, and a defined failure policy](./assets/hero.png)

*~12 min read · [Play the interactive 3D simulator](https://claude.ai/artifact/3VKXCJtG1hzvxowWMcpWBj) · [Atomic Redis Lua script](./token_bucket.lua)*

"Design a distributed rate limiter" sounds like a token bucket question.

It isn't. Not at Staff.

The token bucket is the easy part. The interview, and prod, is everything around it:

- are you enforcing fair use, or pretending an app-layer limiter stops a DDoS?
- 1M checks/s, 10M keys, ~1,000 gateways, 3 regions, p99 under 5ms added
- two gateways spending the same last token
- one hot tenant pinning one Redis shard
- Redis dying, and nobody decided fail open, fail closed, or local fallback

I wrote this up the way I'd answer it in a Sr/Staff interview, and built a 3D simulator so you can watch it under load instead of staring at boxes and arrows.

Don't just read the diagram. Break it yourself:

[https://claude.ai/artifact/3VKXCJtG1hzvxowWMcpWBj](https://claude.ai/artifact/3VKXCJtG1hzvxowWMcpWBj)

![3D simulator on Normal day](./assets/sim-normal-day.png)

*3D simulator on Normal day. ~16k req/s offered, ~16k allowed, limiter p99 ~1.1ms*

---

## What happens when you don't have one

It's 3 AM. Your pager goes off.

One customer's deploy shipped a retry loop with no backoff. Or a scraper found your /search endpoint. Either way, one tenant is now hitting an expensive endpoint at 50x its normal traffic.

Here's the cascade, roughly in order:

- The expensive endpoint holds DB connections longer than usual. The connection pool fills up.
- Requests start queueing for a connection. p99 latency climbs from 40ms to 8 seconds.
- Healthy customers on every other tenant start timing out. Their SDKs and browsers retry, because that's what retries are for.
- Retries land on top of the original spike. The load roughly doubles, and the pool stays pinned.
- One noisy neighbor just took down every tenant on the platform.

Stripe describes the same pattern in their rate limiter write-up: one user causing a spike, a misbehaving script, or someone deliberately trying to overwhelm the servers, and the goal is to stay up for everyone else.

That's why I think of a rate limiter as a blast-radius boundary, not an API quota counter. The quota is the product feature. The boundary is what keeps one tenant's bad day from becoming everyone's outage.

---

## 1. Break it yourself: the 3D sim

It's a sharded distributed limiter you can play with: traffic sources, a load balancer, 3 gateways, Redis shards 0-3, and the backend services behind them. Live counters for offered load, allowed, 429s, limiter failures, and p50/p99.

What I'd click, in order:

- Normal day: ~16k req/s across all keys. The boring baseline.
- Flash sale x10: 161k req/s offered, ~3.6k/s rejected with 429s. Load spreads across the four shards, but Shard 3 also hosts the big tenant and goes amber at ~72k ops/s. The Pro app blows past its 50/s refill and gets throttled, everyone else keeps going.
- Hot tenant: one key gets loud. Flip on local token leasing (it kicks in above 2k req/s) and watch how many fewer calls hit Redis for that key.
- Kill shard: the replica gets promoted in ~15s. Writes since the last replication are lost, so you get a short over-allow.
- "When Redis fails" dropdown: switch between Local fallback bucket, Fail-open, and Fail-closed, and watch who gets in.

Every section below maps to one of these buttons.

![3D simulator on Flash sale x10](./assets/sim-flash-sale.png)

*3D simulator on Flash sale x10. 161k req/s offered, 157k allowed to backends, 3.6k/s 429s, Shard 3 amber at 72k ops/s*

---

## 2. Spend the first 5 minutes on scope

Scope isn't paperwork. It's where you show you understand what the limiter is for.

For every clarifying question I say my assumption out loud, so the interview keeps moving even if they say "you decide".

The one that reframes everything: are we enforcing fair usage and quotas, or defending against abuse and DDoS?

Volumetric L3/L4 attacks are a CDN + WAF problem. An app-layer limiter handles fair use plus L7 abuse.

Assumptions I'd lock in:

- server-side shared service, enforced at the gateway, plus a thin SDK for internal service-to-service calls
- limit by API key or tenant, IP only for unauthenticated traffic, optional per-endpoint rules
- one request can face several rules (10/s and 100,000/day). It passes only if every rule passes.
- per-plan rules, changes live within 10 seconds
- some requests cost more than 1 (a search can cost 5)
- bursts allowed. Rejected = 429 + Retry-After. No queueing.
- fail open by default for browse and public reads, local fallback bucket for checkout and payments, fail closed only for login, OTP, and password reset
- per-region enforcement with async global reconciliation, global only for paid quotas
- shadow mode for every new rule

**Non-goals, said out loud:** volumetric DDoS, queueing, billing-grade metering, client-side throttling libraries.

---

## 3. The numbers that decide the design

### Targets

- added latency: p50 \< 1ms, p99 \< 5ms
- 1M checks/s peak, 10M active keys, ~1,000 gateway nodes, 3 regions
- 99.99% on the decision path. A limiter outage never takes the API down.
- within ~5-10% of the limit for traffic shaping, exact for paid quotas

### Back of envelope

- busiest region (~40% of traffic): ~400K checks/s
- per gateway: 1M / 1,000 = ~1,000 checks/s
- ~150B per key, ~450B with 3 rules (second, minute, day)
- 10M keys x 450B = ~4.5GB. Memory is not the problem.
- keep a Redis primary near 40K ops/s for headroom
- 400K / 40K = ~10 primaries, provision 12 for skew
- fleet: 12 primaries + 12 replicas x 3 regions = ~72 Redis nodes

**Takeaway:** the hard part is 400K small, latency-sensitive ops/s in one region. That's why the deep dive is one atomic round trip, key sharding, and local leasing for hot keys.

---

## 4. One request

1. Client sends a request with its API key through the load balancer to any gateway.
2. Gateway derives the limit key and finds matching rules in its in-memory cache. No network call.
3. One Lua call to the key's Redis shard: refill, check cost, deduct. Atomic.
4. Redis returns the verdict + tokens left.
5. Allowed: forward it, add X-RateLimit-\* headers. Rejected: 429 + Retry-After, backend never sees it.

**Detail worth mentioning:** the internal check returns 200 whether the request is allowed or not. "allowed" carries the verdict, so a 5xx always means the limiter itself failed, and the caller applies its fail-open, local-fallback, or fail-closed policy. For high-cost or paid-quota checks, a request_id lets the limiter ignore a retried check instead of charging twice. I wouldn't do it on every 1-token read: storing per-request IDs at 1M checks/s adds ~10M extra Redis keys even with a 10s TTL, which almost doubles memory.

Each rule also carries mode (enforce or shadow) and on_limiter_failure (open, local fallback, or closed), so sensitive endpoints pick their own failure behavior.

---

## 5. Pick the algorithm on purpose

- Fixed window: up to 2x the limit across a window boundary
- Sliding window log: exact, but memory grows with the limit. Too heavy for 100,000/day.
- Sliding window counter: smooth, approximate. Best for strict "N per period" rules.
- Token bucket: bursts up to capacity, then the sustained rate. O(1) state, supports weighted cost. Default.
- Leaky bucket: constant output rate. That's shaping, not rejection, and we don't queue.

I'd ship token bucket for per-second and per-minute rules, and sliding window counter for daily or monthly quotas.

Cloudflare's edge rate limiter is a nice real-world version of the sliding window counter. A fixed window counter resets at every boundary, so traffic can spike right across it. Storing every request timestamp is accurate, but memory and processing grow with the limit, which hurts over long windows like 5,000 requests per hour.

Their fix: keep two counters, the previous window and the current one, and weight the previous one by how much of it still overlaps the sliding window. Their own example, a 50 requests/minute limit, 15 seconds into the current minute, 42 requests in the previous minute and 18 so far:

rate = 42 x ((60 - 15) / 60) + 18 = 42 x 0.75 + 18 = 49.5

Only two numbers per counter, and incrementing is a single atomic INCR. On 400 million requests from 270,000 sources they measured 0.003% of requests wrongly allowed or rate limited, and an average 6% difference between the real rate and the approximation. Approximate, cheap, and good enough at the edge.

---

## 6. The race: one atomic Redis script

Why can't gateways just read-modify-write a counter? Because between reading '1 token left' and writing '0', another gateway reads the exact same '1'. Both think they got it, and the limit leaks.

A Lua script runs atomically on Redis's single thread, so refill, check, and decrement happen in one round trip. It uses Redis TIME, so clock skew between gateways doesn't matter.

Runnable file: [`token_bucket.lua`](./token_bucket.lua)

```lua
-- KEYS[1] = bucket key; ARGV = capacity, refill per ms, cost
local capacity = tonumber(ARGV[1])
local rate     = tonumber(ARGV[2])
local cost     = tonumber(ARGV[3])
local t   = redis.call('TIME')
local now = t[1] * 1000 + math.floor(t[2] / 1000)
local d      = redis.call('HMGET', KEYS[1], 'tokens', 'ts')
local tokens = tonumber(d[1]) or capacity
local ts     = tonumber(d[2]) or now
tokens = math.min(capacity, tokens + math.max(0, now - ts) * rate)
local allowed = tokens >= cost
if allowed then
  tokens = tokens - cost
  redis.call('HSET', KEYS[1], 'tokens', tokens, 'ts', now)
  redis.call('PEXPIRE', KEYS[1], math.ceil(capacity / rate))
end
return { allowed and 1 or 0, math.floor(tokens) }
```

Writes only happen when a request is allowed, so rejected requests are read-only. Under a bot spike, most checks are rejects, and writing on every one of them would add needless write and replication load to a shard that's already under attack.

The expiry equals the time to refill a full bucket, because a missing key is the same as a full one. That keeps memory bounded to recently active keys. Skipping writes on rejects doesn't break this: a key whose requests keep getting rejected only expires once it would have refilled to full anyway.

Several rules on one caller: give the keys a shared hash tag ({ak_9f3c}:minute, {ak_9f3c}:day) so they land in one Redis Cluster slot. One script checks every rule and deducts only if all pass.

---

## 7. Hot keys: local token leasing

Why does one customer melt a whole shard? Because sharding hashes by caller key, so all 100K requests from one tenant hit the exact same Redis shard, on one CPU core.

Sharding by caller key spreads load across ~12 primaries per region. That works fine until one key gets hot.

Two fixes, combined:

- Local token leasing: a gateway asks Redis for a batch of tokens (say 50) and spends them locally, going back only when the lease runs out. At 1 token per request, a 50-token lease serves ~50 requests, so Redis calls for that key drop by ~50x. Cost: accuracy. Total over-allow is bounded by lease size x number of gateways.
- Bucket splitting: split a very hot key into N sub-buckets (key:0 to key:N-1), each with 1/N of the capacity. Load spreads across shards, small imbalance error.

Leasing only turns on for keys above a traffic threshold, so normal keys stay exact.

**Worked bound.** Say a tenant is limited to 100K req/s, and 100 gateways each lease 50 tokens at a time.

- Worst-case over-allow in flight = lease size x gateways = 50 x 100 = 5,000 tokens.
- Drift = 5,000 / 100,000 = 5%. Inside the ~5-10% tolerance from section 3.
- Redis ops for that key: without leasing, up to 100K checks/s land on one shard. At 1 token per request, each 50-token lease serves ~50 requests, so Redis sees ~100K / 50 = ~2K lease calls/s, about 50x fewer.

So leasing trades a bounded, known error for ~50x less pressure on the hot shard. Smaller leases mean tighter accuracy and more Redis calls. That's the knob you tune, and saying so is the Staff part.

In the sim: Hot tenant, then the local token leasing toggle (>2k req/s).

**Follow-up:** one customer sends 500K req/s. Leasing + splitting + a coarse per-customer cap at the edge, so the full volume never reaches Redis.

---

## 8. Kill a shard: when Redis fails

Why plan for Redis dying? Because the limiter sits in front of every request, so if it breaks and nobody decided what to do, it can take the whole API down with it. The choice is per endpoint: let traffic through, keep limiting locally, or reject.

The rule I design around: the limiter may degrade, but it must never be the reason the API is down.

- Redis primary fails: replica promoted (~15s in the sim). Checks time out at 5ms meanwhile and use the local fallback. Writes since the last replication are lost, so a brief over-allow.
- Redis slow or partitioned: circuit breaker opens after consecutive timeouts. Each gateway enforces a local in-memory bucket sized at the global limit / node count. Breaker half-opens to probe.
- Login, OTP, or password reset: rule sets on_limiter_failure to closed, request rejected. A few false 429s beat unlimited password guesses.
- Rules service down: gateways keep last-known rules in memory and on disk. Changes pause, enforcement continues.
- Mass 429 + synchronized retries: Retry-After carries jitter, clients back off exponentially with jitter. Otherwise the herd lands right at the reset.
- Gateway restart: unused leased tokens are lost. Brief under-allow that refills on its own.

**Why jitter matters, with numbers.** Say 10,000 clients get a 429 with Retry-After: 1 and no jitter. One second later, all 10,000 retry in the same instant. The limiter rejects most of them again, hands out the same Retry-After, and the spike repeats every second. Your rate limiter just turned into a metronome for a thundering herd.

Now spread the retry over a window: retry at Retry-After + random(0, J). With J = 5s, those 10,000 retries spread across 5 seconds, about 2,000/s instead of 10,000 at once. Exponential backoff with jitter on the client side widens that window on every repeated 429.

Every fail-open and fallback event emits a metric and an alert. A silent fail-open means no protection and nobody knowing.

Per endpoint, not one global switch:

- browse, public reads: fail open
- checkout, payments: local fallback bucket (or fail open with a local guard). Don't drop all revenue because Redis blinked.
- login, OTP, password reset: fail closed. Credential stuffing and brute force are worse than a few false 429s.
- local fallback bucket: still limit, approximately, while Redis is gone. This is also what checkout and payments fall back to.

In the sim: Kill shard, then switch the "When Redis fails" dropdown.

**What production looks like:** Stripe runs 4 kinds of limiters together, because one limiter doesn't cover every failure:

- Request rate limiter: caps each user at N requests per second. Their most important one, and it allows brief bursts above the cap for sudden spikes like a flash sale.
- Concurrent requests limiter: caps how many requests a user can have in progress at once, e.g. 20. It targets expensive endpoints, where users retry while waiting and pile more load on the overloaded resource.
- Fleet usage load shedder: reserves a fraction of the fleet for critical requests, e.g. creating charges. Non-critical requests over their share get a 503.
- Worker utilization load shedder: the last line of defense. When workers back up, it sheds lower-priority traffic first, starting with test mode, and does it gradually to avoid flapping.

They also build it so the limiter can't take the API down: if the rate limiting code has a bug or Redis goes down, errors are caught and the limiter fails open so requests still go through. Plus kill switches and feature flags to turn limiters off, and dark launches to watch what a new limiter would block before enforcing it. That's the same thinking as the fallback policy above and shadow mode in section 10.

One nuance I'd add in an interview: Stripe's default is fail open, which matches my default for browse and public reads. For checkout and payments I'd use a local fallback bucket (or fail open with a local guard), not fail closed, because dropping all revenue on a Redis blip costs more than briefly allowing some extra traffic. Fail closed is for login, OTP, and password reset, where credential stuffing and brute force are worse than a few false 429s.

Why not count in each gateway's memory and skip Redis? The load balancer spreads requests unevenly and nodes scale up and down, so limit / N is wrong for skewed traffic. Good fallback, bad primary.

---

## 9. Multi-region

Why not keep one global counter for all 3 regions? Because a round trip across regions takes 50-150ms, and the whole limiter budget is 5ms. So each region counts locally and they sync up after the fact.

- One global Redis: 50-150ms across regions, exact. Fails the 5ms budget.
- Independent regional limits: simple, but the global total gets exceeded when traffic is uneven.
- Regional enforcement + async sync: chosen.

Each region enforces locally and, about once a second, publishes tokens consumed per hot key to the other regions, which subtract them from their local buckets. Overshoot is brief and converges within seconds. Paid quotas that must be exact go to the key's home region, one cross-region hop on those checks only.

---

## 10. Shadow mode, canary, kill switch

A bad rule can block every customer.

Shipping a rule is a deploy. Treat it like one.

- validate rules against a max blast radius
- shadow mode first: log would-be rejections, don't enforce
- canary in one region
- then everywhere
- operator kill switch + overrides
- auto-revert if the 429 rate jumps after a rule change

Rules reach gateways through a change stream with a 5s poll as backstop, inside the 10s target. Every change is audited, rollback = previous version number.

---

## 11. Senior vs Staff

Nobody fails this question on the token bucket. They fail it on everything around it.

Same design. The difference is how much of the problem you own.

| Area | Senior | Staff |
|------|--------|-------|
| **Scoping** | asks good questions, lists requirements. | reframes fair use vs DDoS, names what's out of scope and the business risk of each choice. |
| **Design** | a working distributed design with Redis. | compares alternatives, picks one against the requirements, says what new fact would change the choice. |
| **Depth** | token bucket + atomic updates. | hot keys, the error bound of leasing, cross-region convergence, per-endpoint failure policy. |
| **Operations** | mentions metrics. | shadow + canary rollout, kill switch, alerts on fail-open, on-call ownership. |
| **Organization** | designs the service. | build vs adopt (e.g. Envoy's rate limit service), API contracts for other teams, SLOs, migration path. |

**On build vs adopt:** Envoy is the reference point. It integrates with a global rate limit service over gRPC, calling it per new connection or per HTTP request where the route says to. Any service that implements the protocol works, and Envoy points to a reference implementation written in Go with a Redis backend. It also supports local rate limiting in front of the global check, so a local token bucket absorbs big bursts before the global limit does the fine-grained work.

So the Staff answer isn't "I'd build Redis + Lua". It's: adopt the gateway plumbing if your proxy already supports it, and spend your engineering time on the parts that are actually yours, like rules, hot keys, failure policy, and rollout.

### 45-minute pacing

| Minutes | Focus | Board |
|---------|-------|-------|
| 0-5 | clarifying questions + assumptions | scope, scale, failure policy |
| 5-10 | requirements, estimation, API | targets and the check call |
| 10-20 | high-level design | architecture + one request walkthrough |
| 20-35 | deep dive | algorithm, atomic Redis script, hot keys, multi-region |
| 35-42 | failure modes + trade-offs | failure table |
| 42-45 | wrap-up | what I'd build first, what I'd measure |

---

## Go break it

Play with the simulator: [https://claude.ai/artifact/3VKXCJtG1hzvxowWMcpWBj](https://claude.ai/artifact/3VKXCJtG1hzvxowWMcpWBj)

Try Flash sale x10, then Hot tenant with local leasing, then Kill shard and flip "When Redis fails".

Which one would you click first: flash sale, hot tenant, or kill shard?

This is the first of many deep dives on understanding system design from the ground up—with interactive 3D sims you can actually break. Follow if you want the next one.

---

## Further reading

- [Stripe Engineering: Scaling your API with rate limiters](https://stripe.com/blog/rate-limiters)
- [Cloudflare: How we built rate limiting capable of scaling to millions of domains](https://blog.cloudflare.com/counting-things-a-lot-of-different-things/)
- [Redis docs: Lua scripting and EVAL atomicity](https://redis.io/docs/latest/develop/programmability/eval-intro/)
- [Envoy Proxy docs: Global rate limiting](https://www.envoyproxy.io/docs/envoy/latest/intro/arch_overview/other_features/global_rate_limiting)

---

[← Back to series index](../README.md)
