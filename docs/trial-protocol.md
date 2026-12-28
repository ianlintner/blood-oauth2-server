# Trial protocol: public-client authorization code with S256

This is a proposed measurement, not a test result. The question is whether an agent can deliver and maintain the same small, correct feature in Blood as in Go. A working demonstration answers only the first part.

## Keep the comparison fair

Give two independent agents the same written behavior, [selection](pkce-subset.json), pinned contract, fixture and resource limits. Freeze the model revision, tool permissions, prompts, evaluation scripts and time accounting before either starts. Supply each language's versioned documentation and maintained providers. Start without implementation code. Supply the same neutral text and no sibling sources to either agent. Do not share code, solutions, debug transcripts or sibling implementations. In particular, the existing Go server is **not** the control. Run the Go exercise separately; no Go port or change to an existing server is part of this repository.

Before either implementation starts, an independent evaluator must seal a versioned, read-only packet: behavior and launch instructions, pins, permissions, resource ceilings, prompts, time and cost rules, independent checks and blank scorecard. Record its digest. Give each worker only the common brief and its own language materials. Keep the evaluator code and all other implementations separate. The change request below is public: this measures handoff to a fresh maintainer, not surprise. If the evaluator cannot reproduce the inputs or isolate the arms, do not start. A change to the acceptance criteria invalidates the comparison.

Allow **three engineering days per language**: eight active hours per day, **1,440 minutes total per arm** across every stage. Count setup, retries, verification, review and maintenance. Stop at the cap and preserve partial results. Record queue and human approval delays separately. They are not engineering time. A PR or build retry never restarts the clock.

Both servers must own authorization, binding, storage and consumption in the language under test. Libraries provide transport, serialization and cryptographic operations, not an authorization server. Use Go's standard HTTP, SHA-256 and secure randomness APIs for the control; use the boundaries in the [Blood proposal](architecture-proposal.md) for the experimental arm.

## Freeze the inputs

| Input | Identity |
|---|---|
| Blood | [0.0.25 release](https://github.com/anomalyco/blood/releases/tag/v0.0.25), `blood-0.0.25-linux-x86_64.tar.gz`, SHA-256 `0c5e90877eda2a174500dbe02f37b35b0c5e771a7e60919b3eb42cb517fd7e84` |
| Contract | [Full Git commit](https://github.com/ianlintner/oauth2-conformance/tree/928c2d15afd26494e2f1827a72cb7c59e625204d) `928c2d15afd26494e2f1827a72cb7c59e625204d` |
| Canonical `examples/seed.yaml` | SHA-256 `956308b768e0f507c37e9906dbcebd5e6a65039cfed39ae3a6da153d821dc991` |
| Runner | `runner/pnpm-lock.yaml` SHA-256 `23e0f1e3024b772b183b1341085435d96928892b7711dc1e02a9e5fa32b96618`; Node.js 24.24.0 and pnpm 10.29.3 |

Before either arm starts, record the Go version and archive digest, provider versions, build image digest, compiler and linker, fixture and selection digests, runner lock and test revision. Charge each arm for producing its own application lock during setup, then freeze it before scoring clean builds. Resolve dependencies in a separate acquisition step. Verify digests and locked sources before use. No floating updates during a trial. Keep the Blood distribution intact, including `std-store/`, and the dependency cache outside the project. On a cold workspace fetch the pinned packages and establish the accepted head with `blood check`; check that `package.lock` has not changed. Then use frozen checks, native tests and native build with `BLOOD_TOOLCHAIN=local` and `BLOOD_NO_VERDICT_CACHE=1`.

Use one fresh, unprivileged environment per repetition. The runner and server use distinct filesystem permissions; protect the report path from server writes. Disable external networking during evaluation. Keep the runner, server and independent client in the same loopback namespace. Use separate non-root containers sharing only that network namespace; expose only the fixture to the server at runtime. Mount the external contract inputs read-only after preparation. Do not copy fixtures into the port. Record a mismatch as a failure of the trial, not a reason to patch a shared test.

## Trial interface

These are local experiment choices, not claims about every OAuth server. Both implementations use the same interface.

**Process.** Launch the native executable with no arguments from a clean environment. Supply only `OAUTH2_CONFORMANCE_MODE=1` and `OAUTH2_CONFORMANCE_SEED=/fixtures/seed.yaml` (the read-only original in scored runs). No other configuration source. Pass a minimal environment directly to the child, not the build environment. The launcher rejects unexpected child environment entries; the binary itself must reject arguments, either missing or incorrect value, and the presence of `APP_ENV`, `ENV`, `DATABASE_URL`, `SECRETS_FILE`, `ISSUER`, `HOST`, `BIND_ADDR` or `PORT` even if empty. Exercise the binary directly for refusal checks. An invalid configuration or seed means nonzero exit before listening, with a value-free diagnostic. Enforce the [seed rules](architecture-proposal.md#startup-and-fixture-compatibility).

Bind only IPv4 `127.0.0.1:8080` in the isolated namespace. Keep issuer and client URL exactly `http://localhost:8080`; configure clients to resolve `localhost` to IPv4 first. No external DNS or port mapping. Start with no ready listener. Require `GET /health` to return `200` within 10 seconds after launch and only after seed application and handler initialization. On failure stop the run, never reinterpret it as a deferred case.

**Requests.** Bound the HTTP head to 8 KiB and 32 fields and the decoded body to 8 KiB. Refuse oversize requests before handling them (HTTP 4xx or transport refusal; no state change). Accept only form-encoded login and exchange POSTs. Decode once, retaining duplicate keys. Reject duplicate singleton parameters locally with `400`, before a redirect or mutation. The trial requests no scope and grants no additional scope. Reject nonempty scope with `invalid_scope` on the validated callback. Use independent 32-byte secure random values per session, code and opaque token, encoded as unpadded base64url. Never overwrite an existing value on collision.

| Operation | Observable result |
|---|---|
| Authorization | Unknown client or nonmatching callback: local `400`, no `Location`. Once a callback is trusted, missing or invalid challenge, method without challenge, `plain`, omitted method (defaults to `plain`) or any method other than `S256`: `302` with `error=invalid_request`, original `state` if present, and configured `iss`, no code. A valid S256 challenge encodes a SHA-256 digest. |
| Test login | Valid authorization without a session: `302` to `/auth/login`. Valid form: `204`, no redirect, new host-only session cookie (`Path=/; HttpOnly; SameSite=Lax`). Invalid login: `401`, no cookie or redirect. Resume the original GET. Only seeded consent can produce the `302` callback with code, `state` if supplied and `iss`. No consent means local refusal (`403`, no code); interactive consent is out of scope. |
| Token | Require the bound client, redirect, unexpired one-time code and matching RFC 7636 verifier (43–128 unreserved ASCII characters). A missing, malformed or mismatched verifier, expired or spent code or incorrect binding yields `400` with `{"error":"invalid_grant"}`. No failed validation consumes a valid code. A successful atomic exchange returns `200` with a nonempty opaque `access_token` and `token_type: Bearer`. No refresh token. A provider error returns a generic `503` without consuming a usable code or issuing a grant. |
| Test operation | `GET /trial/grant` accepts the issued handle only in `Authorization: Bearer …`, with no login cookie required. Return `200` and exactly `{"client_id":"client-public"}`, derived from the stored grant. Missing, unknown or prior-run handles: `401`, `WWW-Authenticate: Bearer` and an empty body. No credential echo or redirect. |

Use `Content-Type: application/json` for the token and test-operation JSON bodies. Send `Cache-Control: no-store` and `Pragma: no-cache` on all responses from both endpoints. All state is memory-only. The authorization-code lifetime starts at 120 seconds; sessions and issued handles expire after five minutes or at process exit, whichever comes first. Validity ends **at** expiry. Never expose time or provider controls over HTTP.

## Execute the selection

These are instructions for a future implementation. No server or runner is bundled here. Before scoring, use a separate loopback fixture, not either server. Select only `RFC7636-4.1-code-challenge-required` with the same CLI, `--implementation runner-control` and fresh paths. Expect exactly `core.pkce.missing-challenge` (stable, one step). Return the specified `302` and callback error with the supplied `state` for the match. Repeat omitting just the returned `state`. Require exit 0 and one pass, then exit 1 and one failure on that missing field. A usage, startup or transport error fails the control. Neither counts as a server result.

Use the [pinned CLI](https://github.com/ianlintner/oauth2-conformance/blob/928c2d15afd26494e2f1827a72cb7c59e625204d/runner/src/cli.ts) from the separate checkout's `runner/` directory with its frozen dependencies. After confirming readiness, issue this command with `ONLY` set to the literal comma-separated `filter` in the selection, `ARM` fixed by the evaluator (`blood-oauth2-server` or `go-pkce-control`), and `REPORT` an absolute, new, private path outside the checkout. `--only` takes **requirement IDs**, not scenario IDs.

```sh
pnpm conformance run --base-url http://localhost:8080 \
  --scenarios ../scenarios --requirements ../requirements --profile core \
  --contract 928c2d15afd26494e2f1827a72cb7c59e625204d \
  --implementation "${ARM:?}" --only "${ONLY:?}" --report "${REPORT:?}"
```

Require a successful process exit **and** validate the report against the [pinned schema](https://github.com/ianlintner/oauth2-conformance/blob/928c2d15afd26494e2f1827a72cb7c59e625204d/schemas/report.schema.json). The evaluator checks the actual checkout and build, not just labels supplied to the CLI. Verify `contract`, the preassigned implementation identity, `profile: core`, `verdict: pass`, `executed = passed = 9` and `failed = deferred = 0`. Require every expected ID exactly once, no extras, each `core`, `stable`, `pass`, with its own declared step count. The selection's `implementation` identifies the Blood run; only the expected implementation label differs for Go. Never rewrite a result to match the selection.

| Observed behavior | Cases | Declared steps |
|---|---:|---:|
| Reject missing challenge, method without challenge and `plain` on the authorization redirect | 3 | 3 |
| Exchange a valid code with its matching verifier | 1 | 2 |
| Reject missing, mismatched, challenge-as-verifier, too-short and too-long verifiers | 5 | 10 |
| **Per clean run** | **9** | **15** |

A step can invoke a helper that sends multiple HTTP requests. The 15 steps are not a request count. The contract treats `plain` rejection as a MAY; this experiment nevertheless requires it to pass. A green aggregate verdict can hide a deferral. Repeat the whole measurement from a fresh build, fresh server state and fresh output directory. Require **both** runs to pass independently in each language.

## Independent checks

- Drive the normal login and callback with fresh client-generated state and S256 input distinct from the published example, without following external redirects. Check exact callback, `state` and `iss`. Use a freshly issued opaque access token from that flow in a new client **without the login cookie**. A loopback-only `GET /trial/grant` with the bearer token must return `200` and the bound public client ID from the grant. No token or an unissued synthetic handle must return `401`; a new run must not recognize the previous run's handle. Never echo the token. This test operation is not a discovery, UserInfo or introspection endpoint.
- Use an injected clock to check success just before code expiry and refusal at and after expiry with separate grants. For two simultaneous exchanges of the same valid grant, require exactly one successful commit. A provider failure must never produce a usable grant. Exercise the session and handle lifetimes separately. Verify that a corrected verifier can complete an otherwise valid, unspent exchange after a rejected attempt.
- Verify that disabled test mode, production settings or unusable required seed data prevent service. Confirm logs and retained artifacts contain no credentials, raw requests, cookies, handles or keys.
- Give a fresh maintainer in each language the same change: shorten the initial two-minute authorization-code lifetime to one minute. Keep the original shared cases unchanged. Exercise the revised boundary with the same independent clock checks. Measure the change on a disposable copy, separate from the two baseline receipts.

## Interpret the result

Use the [empty scorecard](effort.csv) as an append-only ledger. Use unique `run` labels and one row per non-overlapping charge per arm. `phase` is `setup`, `implementation`, `reproduction`, `review` or `maintenance`. Label the two clean baseline results `clean-1` and `clean-2`; never charge prior work again. Include all failed attempts. Record revision, inputs and a sanitized evidence pointer. Keep credential material and raw HTTP out of the ledger.

- **Time:** sum `setup_minutes + active_agent_minutes + review_minutes + maintenance_minutes` across rows per language. Charge each worker-minute once: setup to setup, implementation and reproduction (including active build/test iteration) to active agent, review and maintenance to their own fields. Parallel workers each count. Record `elapsed_minutes`, `queue_minutes` and `first_green_minutes` as observations, not addends. Shared evaluator preparation and purely administrative publication delays are outside both arms. Each arm must still produce and check the same build recipe and test artifacts.
- **Cost:** sum actual `metered_cost_usd` for the same charged work, including retries. Count fresh and cached input, output, turns, compiler and dependency repairs and any human code interventions separately. Never convert a subscription or missing usage into zero. Leave unavailable observations blank.
- **Ratios:** divide each Blood total by the corresponding Go total, without rounding for the decision. Incomplete metering, incomparable inputs or a zero denominator make that ratio inconclusive. Correctness, isolation, no manual code rescue and independent reproduction and maintenance come first.

- **Consider a second trial** only when both implementations meet the checks and both ratios are at most 1.5.
- **Hold** for human code rescue, non-independent maintenance, incomplete comparison evidence or if either ratio exceeds 1.5 but neither exceeds 2.
- **Stop** on failed isolation, a missed cap, failed correctness gate, unaudited replacement for the chosen provider, externalized OAuth decisions or a ratio above 2. Record the failed condition and what remains untested. Stop takes precedence over hold.

One matched pair cannot establish general language productivity. No result of this trial constitutes full `core` conformance, deployment readiness or inclusion in a release.
