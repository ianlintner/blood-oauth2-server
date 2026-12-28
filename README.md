# Blood OAuth2 Server

**Design and build bootstrap only.** There is no runnable server, release or conformance claim here. The native program prints `bootstrap only: no service` and exits. Do not deploy this project.

Can an agent build and maintain a small authorization server in [Anomaly Blood](https://github.com/anomalyco/blood/releases/tag/v0.0.25) with roughly the same effort as in Go? The experiment uses a public client, the authorization code flow and S256 PKCE. Both implementations start from scratch and face the same [pinned contract](https://github.com/ianlintner/oauth2-conformance/tree/928c2d15afd26494e2f1827a72cb7c59e625204d).

| Read | What it defines |
|---|---|
| [Architecture proposal](docs/architecture-proposal.md) | Blood owns the protocol. A narrow OpenSSL 3 adapter supplies digests and randomness. State lives in memory for one run. |
| [Trial protocol](docs/trial-protocol.md) | Equal budgets, isolated builds, a useful-token check and a maintenance exercise. |
| [PKCE selection](docs/pkce-subset.json) | Eight requirements select nine stable cases with 15 steps per run. This is **not** the full `core` profile. |
| [Measurement template](docs/effort.csv) | Fields for recording observed effort and results. |

## Run the checks

You need:

- Linux on x86-64
- Docker Engine that your non-root user can reach
- `bash`, `make`, `git`, `curl`, `jq`, GNU `tar`, GNU coreutils and GNU findutils

Choose a directory that does not exist yet. Its parent must exist, it must be outside this checkout, and its path may contain only letters, digits, `.`, `_`, `-` and `/`.

```bash
export TRIAL_INPUTS=/tmp/blood-inputs
make acquire
make check
```

Run both commands as a non-root user. They refuse to run as root.

`make acquire` is the only step that uses the network. It downloads the pinned contract, Blood 0.0.25, Node.js, pnpm, the build image and the contract runner's locked dependencies, and verifies them. It never reuses a directory. After a failed run, remove the directory or choose another one.

`make check` can be repeated. Each run verifies every input again, then works on fresh copies in disposable containers that have only a loopback interface. It publishes no host ports. It runs:

1. A check that the containers are isolated from external networks.
2. The Blood version check, offline package fetch, type check, lint, native tests and build, followed by the built program, which must exit successfully with the expected output.
3. The Node.js and pnpm version checks, validation of the contract's example seed and the unit tests for the report gate.
4. The contract's real runner against a throwaway fixture, once expecting a pass and once expecting a specific failure.

Step 4 shows that the runner and the report check can tell a match from a mismatch. The fixture is not a server, and its results say nothing about this project's conformance.

The [workflow](.github/workflows/checks.yml) runs the same commands on pull requests and on pushes to `main`.

## Input directory

`make acquire` creates this layout. `make check` refuses any other entry.

| Entry | Content |
|---|---|
| `blood/` | The Blood release, extracted at its root: the `blood` executable and `std-store/` |
| `contract/` | Git checkout of the pinned contract, with the runner's installed dependencies |
| `node/`, `pnpm/` | The pinned Node.js executable and pnpm |
| `package-store/` | Locked Blood dependencies. Empty, because there are none |
| `inputs.json` | Copy of `ci/inputs.json` |

The tree digests in `ci/inputs.json` include directory names. Where its `digestMethod` says `language`, this project uses the name `blood`. The `std-store` digest is computed from inside `blood/`.

## Changing inputs

`ci/inputs.json` pins the external inputs. `ci/check.sh` separately pins the digest of `package.lock`. Treat a change to either as a change that needs review. Do not run `blood pkg update`.

## Safety

Use only synthetic identities on loopback in an isolated test environment. No real credentials, persistent keys, external listeners or production traffic. See the [language security policy](https://github.com/anomalyco/blood/blob/427981f4d5a53da52eaa1f70b75170bd23c2de46/.github/SECURITY.md) for toolchain limitations.

[MIT license](LICENSE)
