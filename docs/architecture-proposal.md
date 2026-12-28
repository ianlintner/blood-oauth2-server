# Blood OAuth2 server — architecture proposal

Status: experimental design only. This is not an implementation or conformance claim.

| Reference | Pinned source |
|---|---|
| Language | [Anomaly Blood 0.0.25](https://github.com/anomalyco/blood/tree/427981f4d5a53da52eaa1f70b75170bd23c2de46) |
| Contract | [`928c2d15afd26494e2f1827a72cb7c59e625204d`](https://github.com/ianlintner/oauth2-conformance/tree/928c2d15afd26494e2f1827a72cb7c59e625204d) |
| Wire references | [Rust](https://github.com/ianlintner/rust-oauth2-server/tree/bc8199eb763165cc7564e1dadb5bf2277906ec09) and [Python](https://github.com/ianlintner/python-oauth2-server/tree/8571a7ce782c4ad939411d6a9c56ec9f094fbb4a) |
| Sibling architecture | [Go](https://github.com/ianlintner/go-oauth2-server/blob/da8ef3a02a2319d92a8cba3e4c25440ae8744d4f/docs/architecture-proposal.md) |

## Goal and boundaries

Establish whether Blood can own the decisions and state transitions of a public-client authorization-code + S256 PKCE flow. Match an unmodified, named subset of the shared black-box contract. Compare implementation, debugging and maintenance effort with a fresh, equal-scope Go control. The [trial protocol](trial-protocol.md) fixes the inputs, independent checks, stop conditions and three-engineering-day limit per language. Do not port or wrap a complete authorization server. No exposed service, third-party sign-in, real data or production traffic.

The first experiment excludes OIDC, discovery claims, signed tokens, refresh, dynamic registration, confidential clients, social login, mTLS, DPoP, admin, durable storage and release packaging. An independent client-facing demonstration must not be confused with full protocol coverage.

## Proposed stack

- Pin Blood 0.0.25 and package sources by digest and commit in a reproducible Linux x86-64 build. Do not follow `dev` or refresh the lock in normal CI. Use native builds and the VM for appropriate pure tests. Keep tooling outside the checkout. Separate dependency acquisition from network-isolated test execution.
- [Blood `pkg/http`](https://github.com/anomalyco/blood/tree/427981f4d5a53da52eaa1f70b75170bd23c2de46/pkg/http) on a loopback-only origin with bounded requests. Treat query and form parameters as sequences; reject duplicate single-valued fields before collapsing them. Validate the exact registered redirect before routing errors. Use the configured issuer, not a request-derived origin.
- Model the protocol as pure decisions over typed inputs. Inject time, entropy, digest and storage at the edges. Constrain effects and foreign symbols explicitly. Do not allow an external provider to decide grant validity, consent or token policy.
- Use a small reviewed OpenSSL 3 adapter for S256 and secure random bytes. Check every result and refuse issuance on a provider failure; no alternate weak generator. Encode opaque values, never implement the primitives. Prototype success says nothing about native TLS, JWT or overall readiness. Use no long-lived signing keys in this phase. Any future signer needs provider-backed, persistent, versioned key references with stable identity across restart; never put private keys into the seed.
- Store run-scoped sessions, one-time codes and opaque grants in one in-memory writer. Bind a code to the authenticated resource owner, client, exact redirect, approved scope, S256 challenge and expiry. The successful transition must atomically consume the code and commit its result once, or leave no issued result. Affine variables do not guarantee storage atomicity. Include an independently clocked state-transition test and a competing-consumer test against the implementation.
- Nothing sensitive in logs, test reports or artifacts. No provider sharing across runs, external listeners or real identities. A process configured outside this explicit lab mode should refuse to serve.

## Conformance contract

The pinned [test-mode interface](https://github.com/ianlintner/oauth2-conformance/blob/928c2d15afd26494e2f1827a72cb7c59e625204d/contract/sut-interface.md), [`examples/seed.yaml`](https://github.com/ianlintner/oauth2-conformance/blob/928c2d15afd26494e2f1827a72cb7c59e625204d/examples/seed.yaml), schemas, runner and scenario files are the source of truth. Check out the full pin in a separate directory and validate the original fixture against the matching schema. Never edit a shared expectation to fit the experiment. No copy of another implementation's fixtures.

### Startup and fixture compatibility

The [trial interface](trial-protocol.md#trial-interface) specifies the exact process environment, wire limits and local checks for **both** languages. Require explicit `OAUTH2_CONFORMANCE_MODE=1` and a read-only `OAUTH2_CONFORMANCE_SEED` path. The test issuer is exactly `http://localhost:8080`, not the bind address. No production mode, alternate database, keys or fallback issuer. Refuse startup before binding if the seed cannot be safely applied. No test routes in ordinary mode.

Separate validation of the published file from runtime compatibility. The external harness validates the **complete canonical file** against its strict pinned schema. In the server follow §2e (D-SEED-1..4): missing version means integer 1; reject any other version, duplicate keys, aliases, invalid recognized records and duplicate client or owner identities. Ignore unknown top-level sections with one name-only warning. Never log a value or raw configuration. The canonical file does not request `signingKeys`; refuse any requested signing keys. Do not enable the optional mTLS, protected-resource or step-up capabilities.

The supported registration is a public client with no secret, authentication method `none`, only `authorization_code`, a single exact HTTPS redirect and no additional client features. Do not infer support from the ID. The pinned seed admits `client-public` with `https://client.example/callback`. Skip **whole** unsupported registrations with a warning, including confidential, refresh, native-scheme and HTTP loopback registrations. Validate the seeded owner records; accept the typed optional `email` and `acr_levels` but do not use them as claims or policy. Consent is the intersection of `auto_approve_clients` with loaded clients. References to skipped clients confer nothing. Require the selected client and its seeded auto-approved owner to be usable or fail startup. No partial registration or trimmed seed.

### Authorization and exchange

Use `GET /oauth/authorize`, the seeded `POST /auth/login` form and `POST /oauth/token`. Validate the client and exact registered redirect first. If either is invalid, return a local error, never a redirect. Reject invalid PKCE requests **before** login: the three authorization-error scenarios use a direct GET, not the login helper.

For a valid request without a session, redirect to the relative `/auth/login` path. Follow the pinned [login helper](https://github.com/ianlintner/oauth2-conformance/blob/928c2d15afd26494e2f1827a72cb7c59e625204d/runner/src/helpers.ts): accept the form, issue a fresh session cookie and let the original authorization GET resume. Only seed-listed auto-approval is allowed. Preserve `state`, use the configured `iss` and issue a code only after authentication and authorization. Clients read the registered callback from the response; they never follow it to an external site.

### Evidence

The [selection file](pkce-subset.json) lists eight requirement IDs resolving to nine distinct stable scenarios. Run the pinned runner with `--profile core`, the exact `--only` requirement list, `--requirements`, `--contract`, `--implementation` and `--report`. Assert the returned IDs and per-case step counts against the selection. No `conformance.yaml` until there is a genuine complete claim; the schema requires a nonempty profile list.

## Port map and stages

| Stage | Deliverable | Evidence to continue |
|---|---|---|
| 0 | Locked toolchain, independent runner checkout, fixture validation, CI self-test | Clean native compilation, tests, lint; known matching and mismatching runner controls behave oppositely. |
| 1 | Seed application, loopback configuration and readiness predicate | The canonical seed works, production mode is refused, and no unimplemented capability is advertised. Keep HTTP closed until the flow works. |
| 2 | Domain state and narrow provider | Published S256 known answer, time boundary, single-use transition, provider failure and competing consumption. |
| 3 | Test login, HTTP slice and independent black-box client | Two clean complete subset passes with an independent useful-state check. |
| Later, separate design | SQLite through a maintained engine, transaction and restart proofs; lifecycle, signed-token provider, then optional PostgreSQL | New storage and key model evaluated before expanding profiles. No automatic promotion. |

## Compatibility target

Follow the contract's public routes and fixture behavior rather than copying one implementation's internals. Resolve contradictions against the cited standard and version the contract before changing consumers. Keep project requirements distinct from universal [RFC 7636](https://www.rfc-editor.org/rfc/rfc7636.html) or [RFC 9700](https://www.rfc-editor.org/rfc/rfc9700.html) claims. Neither an upstream demo nor the general claim “OAuth 2.1” is an acceptance test.

## Exit criteria for the first implementation wave

1. Two clean builds from the recorded toolchain and lock. Record code, dependency and runner revisions. Use actual executed tests, not a cached verdict.
2. Exactly nine stable passes, 15 declared steps, no missing, extra, duplicate, failed, deferred or skipped case, including the `plain` rejection. Verify the implementation, full pin, profile, row identities and aggregate counts. Repeat from independent clean state.
3. Independently demonstrate the issued handle works in the [disposable test operation](trial-protocol.md#independent-checks) and confirm isolated clock, one-use and failure behavior. The happy-path YAML checks presence of two response fields; that alone is not enough.
4. A fresh maintainer can reproduce the result and change one scoped requirement with no edits to the acceptance oracle. Record human intervention, effort and costs separately from dependency setup.
5. Stop for unreviewed crypto, ambiguous provider behavior, inability to isolate fixtures or an unmet timebox. Publish no service, release or profile claim from this experiment.
