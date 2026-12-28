# Blood OAuth2 Server

**Design only.** There is no runnable server, release or conformance claim here. Do not deploy this project.

Can an agent build and maintain a small authorization server in [Anomaly Blood](https://github.com/anomalyco/blood/releases/tag/v0.0.25) with roughly the same effort as in Go? The experiment uses a public client, the authorization code flow and S256 PKCE. Both implementations start from scratch and face the same [pinned contract](https://github.com/ianlintner/oauth2-conformance/tree/928c2d15afd26494e2f1827a72cb7c59e625204d).

| Read | What it defines |
|---|---|
| [Architecture proposal](docs/architecture-proposal.md) | Blood owns the protocol. A narrow OpenSSL 3 adapter supplies digests and randomness. State lives in memory for one run. |
| [Trial protocol](docs/trial-protocol.md) | Equal budgets, isolated builds, a useful-token check and a maintenance exercise. |
| [PKCE selection](docs/pkce-subset.json) | Eight requirements select nine stable cases with 15 steps per run. This is **not** the full `core` profile. |
| [Measurement template](docs/effort.csv) | Fields for recording observed effort and results. No trial data yet. |

Use only synthetic identities on loopback in an isolated test environment. No real credentials, persistent keys, external listeners or production traffic. See the [language security policy](https://github.com/anomalyco/blood/blob/427981f4d5a53da52eaa1f70b75170bd23c2de46/.github/SECURITY.md) for toolchain limitations.

[MIT license](LICENSE)
