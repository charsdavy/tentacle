# Contributing to Tentacle

Start from `main`. For a bug, describe what happened and what you expected on a specific macOS or iOS version. For security issues use the [private reporting channel](SECURITY.md).

1. Follow [the build guide](docs/development.md). You can use ad-hoc signing for the simulator and local macOS builds.
2. Keep changes focused and add a regression test when fixing a bug. Update all supported localizations for user-facing text.
3. Run the checks relevant to your change. For project settings edit `project.yml`, run `xcodegen generate` and include the generated project. Keep signing overrides in ignored files.
4. Open a pull request with the behavior change, tests you ran, and any remaining device checks. Use synthetic sessions for captures.

Changes to embedded dependencies should include versions, provenance and notices in [THIRD_PARTY.md](THIRD_PARTY.md). Contributions are made under the [project license](LICENSE) unless explicitly agreed otherwise.
