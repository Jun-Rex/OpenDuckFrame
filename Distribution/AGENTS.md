# Release configuration and notes

[sparkle.json](sparkle.json) holds the public feed URL and public EdDSA key.
[release-notes](release-notes/) contains version-specific public update notes.
The complete workflow and version/build policy is [RELEASING.md](../RELEASING.md).

## Release note authorship

Use [the required Gemini workflow](../RELEASING.md#user-facing-update-copy) before preparing or changing any public release wording. Only Gemini writes the wording in each language. Check the final text against its original response before passing `--notes` to the packager. A successful build or format check does not verify authorship.

## Select the correct lane

Community downloads are signed with the one self-signed certificate in [community-signing.json](community-signing.json), so macOS permissions survive updates, and use independent EdDSA update signatures. Never replace that certificate.
Developer ID distribution has its own signed archive, notarization and DMG flow.
App Store uses its dedicated archive/export configuration and excludes Sparkle.
Keep each lane's actual signing and approval status explicit.

## Inputs and checks

For ordinary local builds, version/build values come from [Apps/Mac/project.yml](../Apps/Mac/project.yml).
A new handed-out binary requires a globally increasing build number under the release policy.
Retrying the exact immutable artifact preserves its identity.
`Scripts/community_release.py` packages and verifies a supplied app; read its arguments and the release guide before invoking it.
It stages website artifacts locally. Publishing a website release requires explicit authorization.
Pair feed/key overrides and keep the private EdDSA key in the existing Keychain storage.
Preserve published release history and record binary source versus packaging source.
Retain checksums, version/build, validation results and distribution channel for the actual artifact.
Verify normal installation at `/Applications/OpenDuckFrame.app`, exact running identity and extra registrations at handoff.
Release metadata and a successful bundle check do not establish update installation or business/visual acceptance.
