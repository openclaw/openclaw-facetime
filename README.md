# OpenClaw FaceTime native components

[![CI](https://github.com/openclaw/openclaw-facetime/actions/workflows/ci.yml/badge.svg)](https://github.com/openclaw/openclaw-facetime/actions/workflows/ci.yml)
[![CodeQL](https://github.com/openclaw/openclaw-facetime/actions/workflows/codeql.yml/badge.svg)](https://github.com/openclaw/openclaw-facetime/actions/workflows/codeql.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

This repository owns the native binaries, build scripts, signing, notarization,
and Homebrew release contract used by the FaceTime plugin in
[`openclaw/openclaw`](https://github.com/openclaw/openclaw).

The TypeScript plugin, configuration, tools, skills, runtime lifecycle, and user
documentation live in the OpenClaw repository. Start with the canonical
[FaceTime plugin guide](https://docs.openclaw.ai/plugins/facetime) and
[recovery guide](https://docs.openclaw.ai/plugins/facetime-recovery).

## Native boundary

The release archive contains exactly seven files:

- `facetime-audio-capture`, an arm64 Core Audio process-tap executable
- `FaceTimeHelper.dylib`, an arm64e + arm64 Mac Catalyst injected helper
- `FaceTimeHelper.build-id`, which binds the helper source and endpoint contract
- `native-protocol.env`, the plugin/native compatibility version
- `VERSION`
- `LICENSE`
- `THIRD_PARTY_NOTICES.md`

The injected helper owns native FaceTime and Phone call control. The capture
executable accepts only Apple-signed FaceTime, Phone, or `avconferenced`
processes and captures the active call process. The OpenClaw plugin owns every
higher-level policy and runtime decision.

The Gateway owns capture shutdown: it sends the safe-close command and closes
stdin before signaling the capture process. Unexpected control-stream EOF keeps
the watchdog running until captured carriers are settled and the owner-handoff
window remains quiet. Stdout loss or a termination signal alone does not authorize
releasing suppression; the control stream determines whether to preserve the
call or settle its carriers.

This is an experimental private-API integration for a dedicated Apple Silicon
Mac. The injected call-control backend requires debugger attachment to protected
Apple applications; the out-of-process capture backend does not. The native
[runtime selector](docs/BACKENDS.md) checks current security policy and confirms
helper initialization before choosing injection. Unsupported or unknown states
select capture without changing the Mac's security settings. The canonical
OpenClaw plugin owns caller admission and must consume that selection.

## Requirements

- Apple Silicon and macOS 14.4 or later
- full Xcode, normally at `/Applications/Xcode.app`
- Node.js 22.22.3+ within Node 22, 24.15.0+ within Node 24, or 26+;
  and pnpm 12.30.1, for this repository's development harness

Vitest 5 does not support Node 25. These Node.js requirements apply to the
development harness; the distributed native binaries do not require Node.js.
For the disclosed eMudhra incident, use Node.js 22.23.4+, 24.22.1+, or 26.15.1+
within those supported lines. The Node.js 26 recommendation also covers the
[JSON.parse security fix](https://nodejs.org/en/blog/vulnerability/december-2026-json-parse-vulnerability).
CI tests the harness and native build on Node.js 26.15.1.

Signed and notarized native binaries are available through
[GitHub Releases](https://github.com/openclaw/openclaw-facetime/releases) and Homebrew:

```sh
brew install openclaw/tap/openclaw-facetime
```

The formula also installs SoX for the OpenClaw host's separate playback process.
Install and configure the plugin separately by following the canonical FaceTime
plugin guide.

## Inspect the capture tool

Run `facetime-audio-capture --help` for usage or `facetime-audio-capture --version`
for the installed archive version. Help also works after any mode and exits before
audio access or helper setup. Run `--list-processes` or `--default-devices` for
read-only diagnostics. Capture and `--check` accept repeated `--process NAME`
options. Each needs a nonblank name. Omit the option to use the default owners.

## Build and verify

Review the source, then run:

```sh
corepack enable
pnpm install --frozen-lockfile
pnpm test
for script in scripts/*.sh; do bash -n "$script"; done
bash scripts/test-native.sh
pnpm build:capture
python3 native/Checks/CaptureCLIChecks.py native/.build/release/facetime-audio-capture
make native-archive
make native-verify
```

`make native-archive` produces an ad-hoc-signed local archive at
`bin/openclaw-facetime-macos-arm64.zip`. It is for development verification and
must not be published. Foundation releases use Developer ID signing and Apple
notarization through the release workflow.

Useful focused build commands:

```sh
pnpm build:capture
pnpm build:helper:macabi
pnpm inject:helper
pnpm inject:helper:phone
```

The injector forcibly terminates an unresponsive debugger after its attach
deadline instead of waiting indefinitely.

The injection commands are development tools and require existing debugger and
loader authorization. Full SIP disablement alone does not establish library
validation compatibility. Use `facetime-audio-capture --select-backend` for the
native setup operation and read [backend requirements and host integration](docs/BACKENDS.md).
These commands never change SIP, TCC, or Developer Tools policy themselves.

## Paired audio driver

The native build scripts can create the paired `OpenClaw-Feed` and
`OpenClaw-Mic` Core Audio driver from pinned BlackHole source:

```sh
pnpm build:driver
pnpm install:driver
```

The generated driver is a separate modified GPL-3.0 artifact. It is ignored by
Git and intentionally excluded from this repository's release archive and
Homebrew formula.

The driver builder and privileged installer limit source downloads to a 30-second connection
timeout and a 120-second total timeout. A timeout or checksum failure stops
the build or installation before extraction or changes to the installed driver; retry once
network access is working.

## Shared native contracts

Two small files intentionally mirror contracts consumed by the canonical
plugin:

- `helper-endpoint.json` is a build input for the injected helper. Its hash is
  part of `FaceTimeHelper.build-id`.
- `native-protocol.env` is included in every release archive. The plugin checks
  it before using installed helpers.

These are native protocol fixtures, not alternate plugin configuration. Any
change must be coordinated with the FaceTime plugin in `openclaw/openclaw` and
validated on both sides.

Incoming-call startup can use the additive answer-call-muted-downlink action to
keep both call directions muted until capture and microphone routing are ready.
The existing set-muted action releases downlink mute when unmuting. Legacy
answer-call behavior and the protocol version are unchanged. Hosts must use the
legacy suppression-first path only when every helper reports the new action as
unknown; incomplete or failed mute results do not authorize fallback. Both host
and native changes are needed to fix startup without an active audio owner.

## Release

See [docs/RELEASING.md](docs/RELEASING.md) for the artifact contract and
workflow, and [FOUNDATION_RELEASE_HANDOFF.md](FOUNDATION_RELEASE_HANDOFF.md) for
the organization-owned release prerequisites.

The repository package is private and exists only to pin the local Vitest
harness and native convenience commands. It is not an npm distribution and
does not register an OpenClaw plugin.

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md) for setup, validation, and the native
ownership boundary, and [CHANGELOG.md](CHANGELOG.md) for changes. Report native
defects through the [issue templates](https://github.com/openclaw/openclaw-facetime/issues/new/choose).
Report vulnerabilities privately using [SECURITY.md](SECURITY.md).

CI validates workflows, tests the harness and native checks, and builds and
verifies the native archive. CodeQL scans Swift, TypeScript, Ruby, and Actions;
it does not analyze the Objective-C helper.

## License

Repository-owned source is available under the [MIT License](LICENSE).
Incorporated and adapted helper source retains the upstream terms recorded in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
