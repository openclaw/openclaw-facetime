# OpenClaw FaceTime Release Handoff

The repository owns only the native FaceTime binaries, their source, signing,
notarization, and releases. The FaceTime plugin lives in `openclaw/openclaw`,
and the install formula lives in `openclaw/homebrew-tap`.

The release workflow signs both Mach-O files with
`Developer ID Application: OpenClaw Foundation (FWJYW4S8P8)`, notarizes
`openclaw-facetime-macos-arm64.zip`, and independently verifies the archive
and online notarization tickets before publication.

## Foundation actions required

### 1. Verify the public download location

`openclaw/openclaw-facetime` is public. Keep the repository and its native release
assets publicly readable so Homebrew can download them without credentials.
Check that the archive URL works anonymously before updating the formula.

### 2. Add organization-managed GitHub Actions secrets

Grant `openclaw/openclaw-facetime` access to these organization secrets.

| Secret                       | Required value                                                                                                |
| ---------------------------- | ------------------------------------------------------------------------------------------------------------- |
| `MACOS_SIGNING_P12`          | Base64 PKCS#12 export containing the OpenClaw Foundation Developer ID Application certificate and private key |
| `MACOS_SIGNING_P12_PASSWORD` | PKCS#12 export password                                                                                       |
| `ASC_KEY_ID`                 | App Store Connect API key ID                                                                                  |
| `ASC_ISSUER_ID`              | App Store Connect API issuer ID                                                                               |
| `ASC_PRIVATE_KEY_P8`         | Complete App Store Connect `.p8` private key contents                                                         |
| `HOMEBREW_TAP_TOKEN`         | Fine-grained token or GitHub App token able to dispatch workflows in `openclaw/homebrew-tap`                  |

The Apple API key must be authorized to notarize software for Team ID
`FWJYW4S8P8`. The tap token only needs Actions write access to
`openclaw/homebrew-tap`. That repository's own `GITHUB_TOKEN` performs the
formula commit.

Check the names without exposing values.

```bash
gh secret list --repo openclaw/openclaw-facetime
```

### 3. Protect the release path

Require pull-request review and the `native` and `Workflow lint` checks on
`main`. Keep the default Actions token read-only. The publication job alone
needs `contents: write` in this repository.

An authorized signer pushes a signed annotated tag for a commit that has
passed push CI on protected `main`. The workflow checks the tag against
`.github/release-allowed-signers`. A manual dispatch from `main` with
`dry_run=true` rehearses signing, notarization, and verification. Only a
signed tag push can publish. See [the release guide](docs/RELEASING.md)
for version preparation and signed recovery tags.

### 4. Verify the Homebrew handoff

Keep `update-formula.yml` active on the tap's default branch, `main`, with
`workflow_dispatch` and the `formula_profile` input. The tap workflow needs
permission to write its own formula. The native workflow only dispatches it.

After publishing a stable release, the handoff compares the tap's
`.github/formula-profiles/openclaw-facetime.rb` with
`packaging/homebrew/openclaw-facetime.rb` at the released source commit.
They must be byte-identical. The custom profile preserves the signed helper
through Homebrew relocation. Keep the seven-file payload in `libexec` and
use the existing profile for updates.

A manual retry reads the native profile from the current protected `main`
commit. Check that its `packaging/homebrew/openclaw-facetime.rb` matches
the tap profile on tap `main` and that its `version.env` still names the
published release. After fixing any profile or access problem, dispatch
`.github/workflows/homebrew.yml` from current `main`. It checks the published
archive and its digest before retrying the tap update without rebuilding.

The first Homebrew-distributed version was `v0.1.1`. Never dispatch
`v0.1.0` to the tap. Homebrew rewrote that helper's install name and
replaced its Developer ID signature.

### 5. Verify the complete user path

On an Apple Silicon Mac, review and trust the OpenClaw tap before installing.

```bash
brew update
brew install openclaw/tap/openclaw-facetime
```

Then verify both installed binaries retain the Foundation signature and Apple
notarization ticket.

```bash
codesign --verify --strict --check-notarization -R=notarized \
  /opt/homebrew/opt/openclaw-facetime/libexec/facetime-audio-capture
codesign --verify --strict --check-notarization -R=notarized \
  /opt/homebrew/opt/openclaw-facetime/libexec/FaceTimeHelper.dylib
```

Finally install or enable the FaceTime plugin from OpenClaw and run its setup
flow. The plugin validates `native-protocol.env` before using the installed
helpers, so incompatible plugin and native releases fail closed.

## Security notes

- Never paste certificates, passwords, API keys, or token values into issues, pull requests, workflow inputs, shell arguments, or this document.
- The workflow imports the certificate into an ephemeral runner keychain and deletes that keychain after signing.
- The injected helper receives its per-install IPC key through a private one-use sidecar. The release binary does not embed a user credential.
- The separately built GPL-derived audio driver is not included in the release archive or Homebrew formula.
