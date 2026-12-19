# System Design from First Principles (with Interactive 3D Sims)

A numbered series on understanding production system design from first principles.

Each episode comes with real numbers, failure modes, runnable code, and an interactive 3D simulator you can break yourself.

## Series index

| # | Topic | What it covers | 3D sim | Status |
|---|-------|----------------|--------|--------|
| `01` | [Distributed Rate Limiter](./01-distributed-rate-limiter/README.md) | Token bucket, atomic Redis Lua, hot-key leasing, failover | [Play 3D Sim](https://claude.ai/artifact/3VKXCJtG1hzvxowWMcpWBj) | Live |
| `02` | *Coming next* | — | — | Upcoming |

## How to use this repo

1. Pick an episode from the index and read its write-up.
2. Open the 3D sim and click the failure scenarios yourself. Breaking it is the point.
3. Run the code (for `01`, the atomic Redis Lua script) against a local Redis.
4. Come back when the next number lands.

Write-ups and launch posts go up on X first: [@Suyash1277768](https://x.com/Suyash1277768)

## License

[MIT](./LICENSE)
