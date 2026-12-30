# Blood OAuth2 Server

**Startup validation and internal grant logic only.** There is no server, release or conformance claim here. The native program checks its launch configuration and seed file, reports the result and exits. It opens no listener and implements no HTTP or OAuth endpoint. Do not deploy this project.

Can an agent build and maintain a small authorization server in [Anomaly Blood](https://github.com/anomalyco/blood/releases/tag/v0.0.25) with roughly the same effort as in Go? The experiment uses a public client, the authorization code flow and S256 PKCE. Both implementations start from scratch and face the same [pinned contract](https://github.com/ianlintner/oauth2-conformance/tree/928c2d15afd26494e2f1827a72cb7c59e625204d).

| Read | What it defines |
|---|---|
| [Architecture proposal](docs/architecture-proposal.md) | Blood owns the protocol. A narrow OpenSSL 3 adapter supplies digests and randomness. State lives in memory for one run. |
| [Trial protocol](docs/trial-protocol.md) | Equal budgets, isolated builds, a useful-token check and a maintenance exercise. |
| [PKCE selection](docs/pkce-subset.json) | Eight requirements select nine stable cases with 15 steps per run. This is **not** the full `core` profile. |
| [Measurement template](docs/effort.csv) | Fields for recording observed effort and results. |

These documents describe the design. Much of it is not implemented.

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

## Grant logic

The program does not call this code yet. Only native tests use it, and its functions are private to the package.

| Source | Content |
|---|---|
| `clock.blood` | Whole-second time and lifetimes. Time is passed in by the caller. |
| `grant.blood` | Verifier and challenge syntax and the S256 derivation. |
| `store.blood` | Codes and handles in memory behind one lock. |
| `provider.blood`, `provider.c` | Secure random bytes and SHA-256 from OpenSSL 3, and no other foreign call. |

The caller of `store_issue_code` must already have validated the client, redirect URI and consent. A code is bound to its owner, client, exact redirect URI, empty scope, challenge and expiry. A nonempty requested scope is refused.

A code is valid for less than 120 seconds after issue, and a handle for less than 300 seconds after exchange. An exchange validates the request, creates the handle and consumes the code in one critical section. A refused request or a provider failure consumes nothing. An existing code or handle is never overwritten.

The native tests replace time and the provider to reach expiry, collision and failure cases.

One test runs two concurrent consumers of the same code against the store in 25 rounds. Every round must end with exactly one commit, and at least one round must show the two store calls overlapping in time. The winner does extra work inside the lock before it commits, to widen the window for a faulty store. The lock is not instrumented, so the test does not observe a consumer waiting for it, and the size of the window is not measured.

The store calls the provider while it holds that lock. A separate check therefore calls both adapter functions from two tasks with no lock around them, and requires at least one round in which the two call loops overlap. It does not observe two threads inside the C functions at the same instant and does not prove thread safety.

There are no sessions yet. Session lifetime is deferred: it is not implemented, tested or passed.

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
- `bash`, GNU `make` 3.82 or later, `git`, `curl`, `jq`, `python3` (with `lzma`), GNU `tar`, `gzip`, GNU coreutils, GNU findutils, GNU diffutils and `sed`

The scripts use the socket named by `DOCKER_HOST`, or `unix:///var/run/docker.sock` when it is unset. If your daemon listens elsewhere, set `DOCKER_HOST=unix:///path/to/docker.sock`. Named Docker contexts and TCP or SSH endpoints are not supported. A context selected with `docker context use` is ignored.

Choose a directory that does not exist yet. Its parent must exist, it must be outside this checkout, and its path may contain only letters, digits, `.`, `_`, `-` and `/`.

```bash
export TRIAL_INPUTS=/tmp/blood-inputs
make acquire
make check
```

Run these commands as a non-root user. The scripts refuse to run as root.

`make acquire` is the only command that uses the network. It downloads the pinned contract, Blood 0.0.25, Node.js, pnpm, the build image, the locked Blood package, the contract runner's locked dependencies and the Debian `libssl-dev` package that supplies the OpenSSL headers. It never reuses a directory. It is complete only when it prints `acquire: complete`; an earlier `acquire: pass` line covers the inputs before the header package. After a failed run, remove the directory or choose another one. Do not run `ci/acquire.sh` directly: it stops at input verification because the header package is not added.

The image is pulled without your Docker configuration or credential helpers. The Blood package is fetched by running the verified Blood release on the host with a new, empty `HOME`. The header package is verified against its pinned digest before it enters the input directory. If Debian no longer serves that file, acquisition fails; there is no fallback.

| Command | What it runs |
|---|---|
| `make check` | All steps below |
| `make test-seed` | Steps 1 to 6 |
| `make test-domain` | Steps 1, 2 and 4. Step 4 runs every native test, not only those of the grant logic. |

Each command verifies every input again, then works on fresh copies in disposable containers that have only a loopback interface. It publishes no host ports. The steps are:

1. Three offline self-tests on synthetic data. They cover contract verification (it runs no repository filter and refuses changed checkouts), the header input gate (it refuses missing, extra or altered inputs) and the image pull (it calls no credential helper).
2. A check that the containers are isolated from external networks.
3. The Node.js and pnpm version checks, strict schema validation of the contract's complete example seed and the unit tests for the report gate.
4. The toolchain, header and library checks, offline package fetch, type check, frozen type check, lint, native tests, frozen build and a check that the program refuses to start without configuration. The native test summary must report no failure, skip or refusal and exactly as many executed tests as the sources declare.
5. Startup tests against the built executable, with the unmodified example seed mounted read-only. They cover acceptance and configuration refusals.
6. Startup tests against the built executable, with disposable synthetic seeds in an empty temporary directory. No contract data is mounted.
7. The contract's real runner against a throwaway fixture, once expecting a pass and once expecting a specific failure.

Step 7 shows that the runner and the report check can tell a match from a mismatch. The fixture is not a server, and its results say nothing about this project's conformance. No step tests an OAuth endpoint.

To run only the self-tests, which need no inputs, network or running daemon:

```bash
bash ci/check.sh selftest
```

The [workflow](.github/workflows/checks.yml) runs `make acquire` once and `make check` twice on pull requests and on pushes to `main`.

## OpenSSL

The build image has `libcrypto.so.3` but no OpenSSL headers or unversioned linker name. Each check extracts only the headers from the verified package. Containers that build the program receive them read-only and lay out `vendor/include` and `vendor/lib` in their scratch copy. `vendor/lib/libcrypto.so` is a copy of the image's library. Its digest must match the pin, as must the library that stays in the image. The header version must match the pinned OpenSSL version. Nothing is written to `vendor/` in the checkout.

## Input directory

`make acquire` creates this layout. `make check` refuses any other or missing entry.

| Entry | Content |
|---|---|
| `blood/` | The Blood release, extracted at its root: the `blood` executable and `std-store/` |
| `contract/` | Git checkout of the pinned contract, with the runner's installed dependencies |
| `node/`, `pnpm/` | The pinned Node.js executable and pnpm |
| `openssl-headers.deb` | The pinned `libssl-dev` package, as downloaded |
| `package-store/` | The locked `pkg/yaml` package and its three receipts |
| `package-store.path` | Where Blood keeps that store, relative to `HOME` |
| `inputs.json` | Copy of `ci/inputs.json` |

`make check` reads `contract/` as plain data and never runs Git against it. It compares `HEAD`, the index and every file with the pinned revision and tree. Containers get a verified copy without `.git`. Containers that build the program use a private copy of the package store and fail if the package, sources or headers change.

The tree digests include directory names. Where `digestMethod` in `ci/inputs.json` says `language`, this project uses the name `blood`. The `std-store` digest is computed from inside `blood/`.

## Changing inputs and sources

`ci/inputs.json` pins the external inputs. `ci/check.sh` separately pins the digests of `package.blood`, `package.lock` and the fetched package store. Treat a change to any of these as a change that needs review. Do not run `blood pkg update`.

`ci/check.sh` lists the source files that it copies into the containers. It fails if a `.blood`, `.c` or `.h` file at the root is added or removed without updating that list.

## Safety

Use only synthetic identities in an isolated test environment. No real credentials, persistent keys, external listeners or production traffic. See the [language security policy](https://github.com/anomalyco/blood/blob/427981f4d5a53da52eaa1f70b75170bd23c2de46/.github/SECURITY.md) for toolchain limitations.

[MIT license](LICENSE)
