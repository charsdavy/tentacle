# Contributing to Tentacle

**English** · [简体中文](CONTRIBUTING.zh-Hans.md) · [日本語](CONTRIBUTING.ja.md)  |  [Project home](README.md)

Start from `main`. For a bug, describe what happened and what you expected on a specific macOS or iOS version. For security issues use the [private reporting channel](SECURITY.md).

1. Follow [the build guide](docs/development.md). You can use ad-hoc signing for the simulator and local macOS builds.
2. Keep changes focused and add a regression test when fixing a bug. Update all supported localizations for user-facing text.
3. Run the checks relevant to your change. For project settings edit `project.yml`, run `xcodegen generate` and include the generated project. Keep signing overrides in ignored files.
4. Open a pull request with the behavior change, tests you ran, and any remaining device checks. Use synthetic sessions for captures.

Changes to embedded dependencies should include versions, provenance and notices in [third-party notices](THIRD_PARTY.md). Contributions are made under the [project license](docs/license.md) unless explicitly agreed otherwise.

## Documentation

Keep the English page in `name.md`, Simplified Chinese in `name.zh-Hans.md` and Japanese in `name.ja.md`. Update all three together. Only the language selector should switch languages. Run `python3 scripts/check-docs.py` from the repository root to check local links and images.
