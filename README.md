# Blood OAuth2 Server

**Startup validation only.** There is no server, release or conformance claim here. The native program checks its launch configuration and seed file, reports the result and exits. It opens no listener and implements no HTTP or OAuth endpoint. Do not deploy this project.

Can an agent build and maintain a small authorization server in [Anomaly Blood](https://github.com/anomalyco/blood/releases/tag/v0.0.25) with roughly the same effort as in Go? The experiment uses a public client, the authorization code flow and S256 PKCE. Both implementations start from scratch and face the same [pinned contract](https://github.com/ianlintner/oauth2-conformance/tree/928c2d15afd26494e2f1827a72cb7c59e625204d).

| Read | What it defines |
|---|---|
| [Architecture proposal](docs/architecture-proposal.md) | Blood owns the protocol. A narrow OpenSSL 3 adapter supplies digests and randomness. State lives in memory for one run. |
| [Trial protocol](docs/trial-protocol.md) | Equal budgets, isolated builds, a useful-token check and a maintenance exercise. |
| [PKCE selection](docs/pkce-subset.json) | Eight requirements select nine stable cases with 15 steps per run. This is **not** the full `core` profile. |
| [Measurement template](docs/effort.csv) | Fields for recording observed effort and results. |

These documents describe the design. Most of it is not implemented.

## What the program does

It takes no arguments and requires exactly these two values:

```text
OAUTH2_CONFORMANCE_MODE=1
OAUTH2_CONFORMANCE_SEED=/fixtures/seed.yaml
```

No other seed path is accepted. It refuses to start if `APP_ENV`, `ENV`, `DATABASE_URL`, `SECRETS_FILE`, `ISSUER`, `HOST`, `BIND_ADDR` or `PORT` is present, even if empty.

The seed must have the issuer `http://localhost:8080` and usable client and owner records. The program registers only public clients with authentication method `none`, only the `authorization_code` grant, one HTTPS redirect URI and no other feature. It skips every other valid registration as a whole. It requires one particular client, callback and resource owner from the pinned example seed, including that owner's consent to the client.

| Result | Output | Exit |
|---|---|---|
| Seed accepted | `seed accepted; no service started` on standard output. Warnings, if any, on standard error. | 0 |
| Refused | `startup refused: invalid configuration` or `startup refused: unusable seed` on standard error | Nonzero |

Messages never contain seed values. Warnings give a count of skipped clients, the names of disabled optional sections and sanitized names of unknown top-level sections.

## How URIs are checked

The program checks the syntax of `http` and `https` URIs in redirect, logout and protected resource fields, following [RFC 3986](https://www.rfc-editor.org/rfc/rfc3986). A malformed one makes the whole seed unusable, even on a client that would be skipped.

- Only URI characters are allowed. Spaces, controls, non-ASCII characters and ``" < > \ ^ ` { | }`` must be percent-encoded. Each `%` needs two hex digits.
- The URI needs `//` and a host. It may have userinfo with a single `@` and a numeric port.
- Brackets may only enclose a host that is a well formed IPv6 or `IPvFuture` address.
- Logout and resource URIs start with lowercase `http://` or `https://` and have no fragment. A resource URI also needs a non-empty path.
- A redirect URI with a fragment does not abort startup on that account. Its client is skipped.

This is not a complete URI validator. It does not check host names against DNS rules or port numbers against a range, and it does not decode percent-encoded bytes. IPv6 zone identifiers are refused. Redirect URIs with any other scheme, such as native application schemes, are not checked and their clients are skipped. Nothing is resolved, normalized or contacted.

## Run the checks

You need:

- Linux on x86-64 that can run the pinned Blood release (the workflow uses Ubuntu 24.04)
- A local Docker Engine that your non-root user can reach over a Unix socket
- `bash`, `make`, `git`, `curl`, `jq`, `python3`, GNU `tar`, `gzip`, GNU coreutils, GNU findutils, GNU diffutils and `sed`

The scripts use the socket named by `DOCKER_HOST`, or `unix:///var/run/docker.sock` when it is unset. If your daemon listens elsewhere, set `DOCKER_HOST=unix:///path/to/docker.sock`. Named Docker contexts and TCP or SSH endpoints are not supported. A context selected with `docker context use` is ignored.

Choose a directory that does not exist yet. Its parent must exist, it must be outside this checkout, and its path may contain only letters, digits, `.`, `_`, `-` and `/`.

```bash
export TRIAL_INPUTS=/tmp/blood-inputs
make acquire
make check
```

Run these commands as a non-root user. They refuse to run as root.

`make acquire` is the only step that uses the network. It downloads the pinned contract, Blood 0.0.25, Node.js, pnpm, the build image, the locked Blood package and the contract runner's locked dependencies. It never reuses a directory. After a failed run, remove the directory or choose another one. The image is pulled without your Docker configuration or credential helpers. The Blood package is fetched by running the verified Blood release on the host with a new, empty `HOME`.

`make check` can be repeated. Each run verifies every input again, then works on fresh copies in disposable containers that have only a loopback interface. It publishes no host ports. It runs:

1. Two offline self-tests on synthetic data. One shows that contract verification runs no repository filter and refuses changed checkouts. The other shows that the image pull calls no credential helper.
2. A check that the containers are isolated from external networks.
3. The Node.js and pnpm version checks, strict schema validation of the contract's complete example seed and the unit tests for the report gate.
4. The Blood version check, offline package fetch, type check, frozen type check, lint, native tests, frozen build and a check that the program refuses to start without configuration.
5. Startup tests against the built executable, with the unmodified example seed mounted read-only. They cover acceptance and configuration refusals.
6. Startup tests against the built executable, with disposable synthetic seeds in an empty temporary directory. No contract data is mounted.
7. The contract's real runner against a throwaway fixture, once expecting a pass and once expecting a specific failure.

`make test-seed` runs steps 1 to 6 with the same input verification and container restrictions.

Step 7 shows that the runner and the report check can tell a match from a mismatch. The fixture is not a server, and its results say nothing about this project's conformance. Steps 3 to 6 test seed handling and process startup only.

To run only the self-tests, which need no inputs, network or running daemon:

```bash
bash ci/check.sh selftest
```

The [workflow](.github/workflows/checks.yml) runs `make acquire` once and `make check` twice on pull requests and on pushes to `main`.

## Input directory

`make acquire` creates this layout. `make check` refuses any other entry.

| Entry | Content |
|---|---|
| `blood/` | The Blood release, extracted at its root: the `blood` executable and `std-store/` |
| `contract/` | Git checkout of the pinned contract, with the runner's installed dependencies |
| `node/`, `pnpm/` | The pinned Node.js executable and pnpm |
| `package-store/` | The locked `pkg/yaml` package and its three receipts |
| `package-store.path` | Where Blood keeps that store, relative to `HOME` |
| `inputs.json` | Copy of `ci/inputs.json` |

`make check` reads `contract/` as plain data and never runs Git against it. It compares `HEAD`, the index and every file with the pinned revision and tree. Containers get a verified copy without `.git`. Containers that build the program use a private copy of the package store and fail if the package changes.

The tree digests include directory names. Where `digestMethod` in `ci/inputs.json` says `language`, this project uses the name `blood`. The `std-store` digest is computed from inside `blood/`.

## Changing inputs and sources

`ci/inputs.json` pins the external inputs. `ci/check.sh` separately pins the digests of `package.blood`, `package.lock` and the fetched package store. Treat a change to any of these as a change that needs review. Do not run `blood pkg update`.

`ci/check.sh` lists the source files that it copies into the containers. It fails if a `.blood` file at the root is added or removed without updating that list.

## Safety

Use only synthetic identities in an isolated test environment. No real credentials, persistent keys, external listeners or production traffic. See the [language security policy](https://github.com/anomalyco/blood/blob/427981f4d5a53da52eaa1f70b75170bd23c2de46/.github/SECURITY.md) for toolchain limitations.

[MIT license](LICENSE)
