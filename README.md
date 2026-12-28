# openjdk feedstock

OpenJDK (Eclipse Temurin JRE) as a tebako **runtime** — the hermetic
`java` engine (spec 28/29): the release ships the pair per platform, the
tebako-owned wrapper exe (`tebako-runtime-launcher`, the process entry
point) plus the env image (`.tfs`, mounted — never extracted).

- **kind:** runtime (`engine: java`, `implementation: temurin`)
- **upstream:** Temurin JRE 21.0.12.1+1 (Adoptium) + GraalVM CE 25.6.5.1
  (JDK 25.0.5.1), repacked — no compilation
- **artifacts:** `tebako-runtime-<tebako-line>-<implementation>-<version>-<platform>[.exe]`
  + `.tfs` + `.sha256` sidecars + `<stem>.manifest.json` release shards
  (+ a detached `.asc` per served name on signing-enabled lines), and
  this registry (`tpkg-registry.yaml`) on the repo's default branch
- **visibility:** `exec-cache` (spec 29 §3) with the link-unit preload
  shim granted on POSIX (the jail survives the exec into the JVM)

Supported lines: this recipe tracks LTS lines only — `temurin` on JDK 21
and `graalvm` on JDK 25 (a JDK; the Temurin 25 line is not a separate
flavor). Java 27 (`27.0.1.1+4`, a non-LTS feature release) is
deliberately not added. Temurin 21 is held at 21.0.12.1+1: Adoptium's
newer `jdk-21.0.13.1+2` publishes no `aarch64-windows` JRE asset, so the
declared `aarch64-windows-ucrt` leg cannot be pinned. The release
monitor reports the hold (never red) and opens the bump PR once the
missing asset lands upstream.

The artifact name carries the distribution segment
([tebako#716](https://github.com/tamatebako/tebako/issues/716)): new
publishes spell
`tebako-runtime-<tebako-line>-<implementation>-<version>-<platform>`,
where `<implementation>` is the flavor's identity (`temurin` or
`graalvm` — both flavors ship in the same release). Releases already
published keep the segment-less spelling
(`tebako-runtime-<tebako-line>-<version>-<platform>`) forever: they are
immutable and sha256-pinned in this registry, and re-running an old tag
composes that ref's own names, self-consistently. Tooling that reads
artifact names (the registry mirror, the release gem) accepts both
spellings.

Consumers' app payloads declare
`runtime_requirement: {engine: java, constraint: ">= 21"}` on their
entrypoints; the dispatcher resolves the newest compatible cached
runtime (or downloads + verifies it from this repo's release index).

> The spec-30 dispatch surface for a runtime's OWN entries
> (`tebako run openjdk:java`, shimmed `java`) is PLANNED product-side.
> Until it lands the JRE's tools are declared in the runtime manifest's
> additive entrypoints list (the registry carries no entrypoints on
> kind: runtime) and the interpreter answers the spec 17 wire directly
> (`--tebako-entry java …` on the wrapper exe).

Toolkit era: pre-promotion this repo shipped `kind: toolkit` payloads
(`openjdk-21.0.12-<platform>.tfs`, tags like `21.0.12-2`). Runtime
release tags follow spec 13 §4a: `v<tebako-line>` for the line's first
release, or `v<tebako-line>-<N>` (`N` digits ≥ 2) for a later release on
the same line — the tag IS the tebako line the pair builds against, and
the serial rides the tag only (never the pin, asset stem, or store id).
A release-monitor bump merged to main mints the next tag on its line
(tag-on-merge) and publishes through the tag-push build; a tools-pin
roll changes the line's tooling and mints no tag.

## The macOS dyld plane (tebako#1117)

The hardened runtime strips `DYLD_INSERT_LIBRARIES` at exec on macOS 14
when the EXEC TARGET's own signature lacks
`com.apple.security.cs.allow-dyld-environment-variables` (the
tebako-runtime-r#5 class). Under exec-cache neither target's core IO
rides an insertion, so the wrapper's profile
(`tools/runtime.entitlements`) needs no dyld grant:

- The **wrapper** (tebako-signed): its boot-head self-insert fires on
  macOS, but the wrapper only mounts, materializes the JDK home, and
  execs — nothing in its process consumes the interpose dylib, so a
  stripped insertion is the product's designed loud fallback. Proven
  on darwin-23 (macOS 14.1.1 arm64): the published 2.8.50 wrapper —
  hardened, with NO entitlements embedded at all — boots
  `java -version` green from the materialized home.
- The **JVM** (Temurin's bytes, byte-identical): core IO reads the
  materialized host-real JDK home — no shim needed. The image's
  `preload_shim` grant serves only the jail's host-IO binding across
  the exec, and the insertion's survival is governed by TEMURIN's
  signature, never this repo's profile: verified on the materialized
  21.0.12 home — `bin/java` is hardened-signed by the Eclipse
  Foundation (JCDTMS22B4) carrying
  `com.apple.security.cs.allow-dyld-environment-variables` (plus
  allow-jit, allow-unsigned-executable-memory,
  disable-library-validation), so even the jail binding survives
  macOS 14.

The grant question reopens only if a future flavor changes shape to
make a tebako-signed exe the insertion target (the python/php/R fs-TU
re-exec shape) — this repack feedstock never builds one.

## Release shape (spec 13 §2a — the de-rendezvous)

On a tag, each build leg **publishes and signs in-leg**: the leg that
built a pair uploads only the write-once names it owns (the wrapper exe,
the `.tfs` env image, both `.sha256` sidecars, the
`<stem>.manifest.json` shard) and — when `TEBAKO_RELEASE_SIGNING_ENABLED`
is armed — signs every one of those served names itself (spec 09 §5's
no-fold rule: nothing is ever "covered by" another artifact's signature;
the shard declares each artifact's `{keyid, asc}` block from the
`TEBAKO_RELEASE_SIGNING_KEYID` repo variable). No shared mutable file
exists, so every leg (2 flavors × 4 platforms, plus temurin's 4
flavor-exclusive legs — the musl pair, x86_64-macos, and
aarch64-windows-ucrt; graalvm ships no upstream build for any of them)
publishes concurrently with zero rendezvous.
Each shard's additive `capabilities` array (spec 13 §2a, tebako#1347) is
computed for the leg: `jit` (the JVM's JIT, both flavors), `musl` on the
musl legs, and `windows_signed` when the sign gate armed Authenticode
(spec 34 §4).

There is **no monolithic `manifest.json` / `SHA256SUMS.txt` release
asset**: both are derivable conveniences, computed consumer-side from
the shards + the asset listing (`tebako-pkg release-index`). The release
notes are written once at release creation (by whichever leg wins the
create race) and never rewritten. Every asset name is write-once: a
re-run skips digest-matching names and loudly keeps differing ones — a
bad published artifact is remedied by `status: withdrawn` in the
registry (spec 04 §2) plus the next patch line, never by
delete-and-replace.

The single `release` job then keeps only the two whole-matrix duties:

1. **Audit** (`tools/audit_release.rb`, read-only) — the expected
   (flavor × platform) matrix, derived from the workflow's own build
   matrix × `Tebakofile`'s pins, must be a subset of the release
   listing; on signing-enabled lines every served name's `.asc` is
   required, and the retired monoliths are refused.
2. **Registry** (`tools/registry_update.rb`) — renders
   `tpkg-registry.yaml` from the release's shards (never from
   templates) and lands it on `main` by bot PR. The merge preserves
   existing versions' rows and any `status: withdrawn` marks;
   `default:` tracks the newest non-withdrawn version.

Tooling specs live in `spec/` (`audit_release_spec.rb`,
`registry_update_spec.rb`) and run in the lint workflow. The release
sign pass is the tebako-release gem's (tamatebako/tebako-release-tooling,
pinned at Tebakofile's `tools.release_tooling`) — its coverage lives
with the gem.
