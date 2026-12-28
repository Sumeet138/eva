# Contributing to Eva

Issues, ideas and pull requests are welcome. Eva is in early development, so expect rough edges.

Contributions are made under the project's licence (see the LICENSE file). Please follow the [code of conduct](CODE_OF_CONDUCT.md).

## Build and test

You need macOS 14 or later on Apple Silicon, and Swift 6 (Xcode or the Command Line Tools).

```sh
swift build
swift test
scripts/build-app.sh
open build/Eva.app
```

All tests must pass before a change is merged.

## Code

| Module | Purpose |
| --- | --- |
| `EvaCore` | Settings, memory, traces and shared types |
| `EvaAccessibility` | Reads and operates the controls on screen |
| `EvaDesktop` | Mouse, keyboard, screenshots and apps |
| `EvaProviders` | Connections to AI models |
| `EvaVoice` | Microphone and speech recognition |
| `EvaAgent` | Plans, acts, checks and asks |
| `EvaApp` | The notch, windows, command line and updates |

Sources are in `Sources/<Module>` and tests in `Tests/<Module>Tests`.

## Conventions

- Use only Apple's frameworks. Eva has no third-party packages.
- Keep comments short and say why, not what.
- Write tests with Swift Testing (`@Test` and `#expect`). Use fakes for the model, input and audio.
- Put new behaviour behind a setting that is off by default. See `preferDesktopApps` and `takeoverEnabled` in `Sources/EvaCore/Config.swift`.

## Report a bug

Open an issue and include:

- what you asked Eva to do
- which app it was in
- what happened, and what you expected
- your macOS version
- the AI provider and model

The trace of the latest run helps a lot. It is in `~/Library/Application Support/Eva-Computer/logs/latest-trace.md`. It can contain your request and text from your screen, so read it and remove anything private before you attach it.

Security problems do not belong in public issues. See [SECURITY.md](SECURITY.md).

## Propose a change

For anything large, open an issue first so we can agree on the approach. Small fixes can go straight to a pull request. Say what changed, why, and how you tested it.

## Safety changes

A change that touches the confirmation prompt, the stop key, or what Eva may click needs tests and a clear explanation of the effect.
