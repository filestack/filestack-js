# FS-13757 — Make a clean `npm install filestack-js` load in Node

*Repo: `filestack-js` · PR base: `v4.develop` (4.x); port PR against `stage` (3.x) links this plan · Size: **L** by rule (published shared library on two release lines), though the code change is 2 files · Lane: normal · Author: Yogesh · Approver: tech lead for the filestack-js track (no CODEOWNERS; decisions row 79) · Plan date: 2026-11-26*

## Problem

A clean `npm install filestack-js` can't be loaded in Node ([FS-13757](https://filestack.atlassian.net/browse/FS-13757)). There are two causes:

1. **`tslib` is missing at runtime.** `tsconfig.json` sets `importHelpers: true`, so `build/main` calls `require('tslib')`. But `tslib` is only in `devDependencies`, so customers never get it.
2. **file-type 22 is ESM-only, and it's loaded with a top-level `require()`.** `src/lib/utils/index.ts` imports `file-type` at the top of the file. The CommonJS build (`build/main`, which Node uses for both `require` and `import` because the package has no `exports` map) compiles that to `require("file-type")` at load time. On Node versions that can't `require()` an ESM package (< 20.19, 22.0–22.11), that throws `ERR_REQUIRE_ESM`, and **the whole SDK fails to load** even though file-type is only used inside `getMimetype`.

Jest doesn't catch this because it runs `file-type` through Babel (`transformIgnorePatterns`), which turns it into CommonJS.

**Reproduced 2026-11-25** with published `filestack-js@4.3.9` in an empty project. `require` and `import` give the same results:

| Node | Clean install | With `tslib` added |
|---|---|---|
| 18.20.8 | `MODULE_NOT_FOUND 'tslib'` | `ERR_REQUIRE_ESM` |
| 20.10.0 | `MODULE_NOT_FOUND 'tslib'` | `ERR_REQUIRE_ESM` |
| 20.19.5 / 22.21.0 / 24.14.1 | `MODULE_NOT_FOUND 'tslib'` | loads |

`origin/stage` and `origin/master` (3.51.x) have identical code (same import, same `tslib` placement, same webpack config).

## Options considered

| Option | Verdict | Why |
|---|---|---|
| Go back to file-type 16.5.4 (last CommonJS release) | **Rejected** | It's affected by GHSA-5v7r-6r5c-r473 (the advisory FS-12788 fixed; affects `>=13.0.0 <21.3.1`). GHSA-j47w-4g3g-c36v also affects 20.0–21.3.1, so only 22.x is clean |
| Make Node use a real ESM build (`exports` map, `.js` extensions, removing `require()`) | **Dropped** (2026-11-26) | It works, but it touches 14 files, changes how every consumer resolves the package, breaks extensionless deep imports, and needs `p-queue` interop shims. Too much risk for this bug |
| Native dynamic import via `new Function('return import(m)')` | Not needed | Works on Node 20.10+, but adds a `.node`/`.browser` file pair, a CSP-sensitive `new Function`, and special test mocking. The plain `import()` below gives the same result on every supported Node |
| **Plain `await import('file-type')` inside `getMimetype` + `tslib` in `dependencies`** | **Chosen** | A 2-file change. The SDK loads on every Node version. Content detection works wherever Node can `require()` ESM (20.19+, 22.12+, 24, 26), which is every Node line still supported today: Node 18 and Node 20 are both end of life. Older Node falls back to the extension detection `getMimetype` already has |

**How the chosen fix works:**
- **CommonJS build (Node):** TypeScript compiles `await import('file-type')` to `Promise.resolve().then(() => require('file-type'))`. The `require` now runs only when `getMimetype` is called, not when the SDK loads.
  - Node 20.19+ / 22.12+ load the ESM package natively.
  - On older Node it throws inside the promise. `getMimetype`'s existing `try/catch` catches it and falls back to the extension / UTF-8 check.
- **ESM build (bundlers):** the native `import()` is kept. The `/* webpackMode: "eager" */` hint makes webpack bundle file-type into the main file instead of a separate chunk.
  - This matters because the prod (`filestack.min.js`) config loses #617's `LimitChunkCountPlugin`: `lodash.merge` merges the `plugins` arrays by index, so the prod `WebpackAssetsManifest` overwrites it (see *Risks*).
  - Without the hint, the min build grew a 261 KB lazy chunk, the same kind of split that broke Angular in FS-12788.

## Spike results (2026-11-26, `origin/v4.develop` @ `ae301d3`, patch in `FS-13757-minimal-fix.patch`)

From a packed tarball installed into an empty project:

| Node | `require` | `import` (incl. `import x from`) | `getMimetype(<PNG bytes>)` | `getMimetype(<PNG bytes>, 'a.png')` |
|---|---|---|---|---|
| 18.20.8 | loads | loads | `application/octet-stream` + warning | `image/png` |
| 20.10.0 | loads | loads | `application/octet-stream` + warning | `image/png` |
| 20.19.5 / 22.21.0 / 24.14.1 | loads | loads | `image/png` | `image/png` |

- **Jest:** 36/36 suites, 539 passed, 4 skipped, coverage 97.07% of lines. All identical to the baseline. Lint is clean.
- **Browser build:** the same files as 4.3.9 (`filestack.{esm,umd,min}.js` + the existing empty chunk), each about 1.8 KB larger. `scripts/check.js` passes.

## Acceptance criteria

| ID | Criterion (observable, testable) |
|---|---|
| AC1 | `npm install <packed tarball>` into an empty project, with no other packages: `require('filestack-js')` and `await import('filestack-js')` both load and expose `init` on Node 18, 20, 22 and 24 |
| AC2 | On Node 20.19+, 22.12+ and 24, `getMimetype(<PNG bytes>)` returns `image/png` (content detection unchanged from today) |
| AC3 | On Node versions that can't `require()` ESM, `getMimetype` doesn't throw: with a file name it returns the extension's type, without one it falls back as it does today |
| AC4 | `tslib` is a runtime `dependency` |
| AC5 | `build/browser/*` has the same files as 4.3.9 (no new chunk), `scripts/check.js` passes, and browser uploads still detect type from content |
| AC6 | The same fix is released on 3.x (`stage`) and 4.x (`v4.develop`) to npm and the CDN |

## Approach

| ID | Step | Files |
|---|---|---|
| A1 | Move `tslib ^2.5.0` from `devDependencies` to `dependencies`; regenerate the lockfile | `package.json`, `package-lock.json` |
| A2 | In `getMimetype`, replace the top-level `import { fileTypeFromBuffer } from 'file-type'` with `const { fileTypeFromBuffer } = await import(/* webpackMode: "eager" */ 'file-type')` inside the existing `try` | `src/lib/utils/index.ts` |
| A3 | Add a short smoke script for CI: pack, install into a temp dir, `require` + `import` + `getMimetype` on Node 18, 20, 22 and 24 | `scripts/smoke-node.sh`, `.github/workflows/node-smoke.yml`, `package.json` (`test:smoke`) |
| A4 | Port A1–A3 to `stage` (3.x) as a separate PR linking this plan | `stage` |
| A5 | After release: Jira comment, replies on GitHub #476, #485 and #489, then close them | — |

Optional, recommended (*Decisions* 1–2): make the old-Node warning appear once instead of on every call, and fix the webpack `lodash.merge` plugin bug.

**Implemented (4.x PR, 2026-11-30):**
- A1–A3.
- Decision 1: the `import('file-type')` promise is cached in `loadFileType`, which logs one short warning if it fails.
- Decision 3: a README note.

Still to do: decision 2 (follow-up), A4 (3.x port) and A5.

## Blast radius

| ID | Node | Kind | Effect of the change | Covered by |
|---|---|---|---|---|
| R1 | `getMimetype` | changed unit | file-type loaded on first use instead of at SDK load; same results on supported Node | T1, T2, T3 |
| R2 | `file_tools.node` `getFile` (2 calls), `file_tools.browser` `getFile` | direct callers | unchanged | T4 (guard, existing suites) |
| R3 | Public `getMimetype` export | contract surface (published API) | same signature and results | T1, T5 |
| R4 | `package.json` dependencies | contract surface (manifest) | `tslib` added (small, no dependencies of its own) | T5 |
| R5 | `build/browser/*` (CDN, and the `browser` field) | contract surface | same files; file-type stays in the main bundle | T6 |
| R6 | `build/module` (bundlers via the `module` field) | contract surface | `import('file-type')` is now dynamic. Bundlers that build from `build/module` (instead of the `browser` bundle) may put file-type in a lazy chunk of the customer's app; that's normal bundler behaviour | QA bundler check |
| R7 | `picker` (4.x), `ui-transforms` / `filestack-dam-logger-ui` (3.x) | consumers in other repos | none expected | manual check: build `picker` against the tarball, upload a PNG with no extension (author) |
| R8 | Customer Node apps (Lambda, NestJS, Express) | external consumers | start loading again | T5 |
| R9 | Data at rest | — | none | n/a |

## Test rows

| ID | Kind | Level | Covers | Planned test (`file::name`) |
|---|---|---|---|---|
| T1 | guard | unit | AC2, R1, R3 | `src/lib/utils/index.spec.ts::getMimetype should detect the mimetype from the file content` |
| T2 | red→green | unit | AC3, R1 | `src/lib/utils/index.spec.ts::getMimetype should fall back to the file name and warn once when file-type cannot be loaded` (`jest.doMock('file-type', () => { throw ERR_REQUIRE_ESM })`) |
| T3 | red→green | unit | R1 | `src/lib/utils/index.spec.ts::getMimetype should not load file-type until getMimetype is called` |
| T4 | guard | unit | R2 | existing `file_tools.spec.node.ts` and `file_tools.spec.browser.ts` |
| T5 | red→green | verification | AC1–AC4, R4, R8 | `scripts/smoke-node.sh` on Node 18, 20, 22 and 24 (fails on 4.3.9: `tslib`, `ERR_REQUIRE_ESM`) |
| T6 | guard | verification | AC5, R5 | `npm run build` → `scripts/check.js`, plus a check that `build/browser` has no new chunk file |
| T7 | guard | unit | R1 | `src/lib/utils/index.spec.ts::getMimetype should fall back to the file name when file-type fails to read the buffer` (covers the existing warning in the changed block) |

**Counts:** unit 5 (4 new + existing suites) · integration 0 · verification 2.

**Results (2026-11-30):**
- T2 and T3 fail on the old `index.ts` and pass with the fix.
- T5 passes on Node 18.20.8, 20.10.0, 20.19.5, 22.21.0 and 24.14.1. Against published 4.3.9 it fails with `Cannot find module 'tslib'`.
- T6: `build/browser` has the same files as 4.3.9.

## Dependencies

- `tslib ^2.5.0` moves to `dependencies`. No new packages. `file-type` stays at `^22.0.0`.

## Coverage

- Target: ≥ 80% of changed lines.
- Baseline: `v4.develop` (`ae301d3`) = **97.07% lines** (statements 97.26%, branches 94.14%, functions 94.89%; 539 passed, 4 skipped), measured with `npx gulp build:typescript && npx jest --coverage --coverageReporters=text-summary` on Node 24.14.1, 2026-11-25.
- Result with the fix (`npm test` on Node 18.20.8, 2026-11-30): **97.12% lines** (statements 97.31%, branches 94.05%, functions 94.92%; 543 passed, 4 skipped).
  - All changed lines in `src/lib/utils/index.ts` are covered.
  - One branch is uncovered: the `e.message` fallback when the load error has no `code`.

## QA notes

On staging:
- **Browser (picker, 4.x stage CDN):**
  - Upload a PNG, a PDF and a PNG renamed with no extension; check the mimetype is detected from content.
  - Check the network panel: no new `*.filestack.min.js` chunk request.
- **Node (tarball from the PR artifact, empty folder):**
  - On Node 22 and 24: `require('filestack-js')` and `import * as filestack from 'filestack-js'`, then `client.upload(Buffer)` of a PNG. Expect a successful upload with `image/png`.
  - On Node 18: the SDK loads and uploads; the mimetype comes from the file name.
- Use a staging key loaded through `docs/tools/secret-helpers/with-env.sh`, never pasted.
- Repeat on the 3.x tarball.

## Risks

| Risk | How we would notice | Mitigation / rollback |
|---|---|---|
| On old Node (< 20.19, 22.0–22.11), `getMimetype` prints the long `ERR_REQUIRE_ESM` warning on every call | Log noise reported by users on EOL Node | *Decision 1*: cache the import and warn once. Functionally harmless |
| On old Node, type detection uses the extension only (a PNG named `photo` → `application/octet-stream`) | User reports | These versions are end of life, and they can't load the SDK at all today, so this is still an improvement |
| A customer bundler that builds from `build/module` puts file-type in a lazy chunk of *their* app | Customer build output | Standard code splitting. Most bundlers use the `browser` bundle, which keeps it inline |
| Latent: webpack `prod` config drops `LimitChunkCountPlugin` (`lodash.merge` overwrites `plugins[0]`). Any future dynamic import without the eager hint splits `filestack.min.js` | New `*.filestack.min.js` files in `build/browser`; T6 | *Decision 2*: fix the merge (concatenate plugin arrays) in this PR or a follow-up |
| Rollback | — | Republish the previous patch and restore the previous CDN build (`filestack-cicd-and-release`) |

## Decisions for the architect

1. **Warn once on old Node?** Cache the `import('file-type')` promise at module level and log one short message (for example "file-type needs Node 20.19+/22.12+; detecting mimetype from the file name"). That's about 5 extra lines. **Recommended.**
2. **Fix the webpack `lodash.merge` plugin bug** (`plugins` arrays merged by index, so the prod build loses `LimitChunkCountPlugin`)? Recommend a **follow-up**, since the eager hint already covers this change and the fix affects all three bundles.
3. **`engines.node`** is `>=8`, which hasn't been true since 3.51.4 / 4.3.8. Recommend leaving it as is in this patch (the SDK now loads everywhere) and documenting "full mimetype detection requires Node 20.19+ / 22.12+" in the README and changelog.
4. **Release as a patch** on both lines (4.3.10 / 3.51.8): no API or resolution change.
5. **Branch names:** `FS-13757-node-cjs-load` (4.x) and `FS-13757-node-cjs-load-v3` (3.x). Not `fix/*`, which deploys to stage on push.
