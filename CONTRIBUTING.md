# Contributing to Eva

Thanks for helping. Bug reports, ideas, documentation fixes and code are all welcome, and small first pull requests are fine. Please follow the [code of conduct](CODE_OF_CONDUCT.md).

- **Small fix?** Open a pull request directly.
- **Something large?** [Open an issue](https://github.com/Sumeet138/eva/issues/new/choose) first, so we can agree on the approach before you spend time on it.
- **Security problem?** Don't open an issue. Follow [SECURITY.md](SECURITY.md).

## 1. Fork and clone

You need macOS 14 or later on Apple Silicon, and Xcode 26 or its Command Line Tools.

[Fork the repository](https://github.com/Sumeet138/eva/fork), then run this with your GitHub username:

```sh
git clone https://github.com/YOUR-USERNAME/eva.git
cd eva
git remote add upstream https://github.com/Sumeet138/eva.git
git switch -c my-change
```

## 2. Build and test

```sh
swift build
swift test
```

The tests use fakes for the model, input and audio, so you don't need an API key to run them.

To work on one module, set `EVA_ONLY`. This builds that module with what it depends on, and runs only its tests:

```sh
EVA_ONLY=EvaCore swift test
```

To try your change in the app:

```sh
scripts/build-app.sh
open build/Eva.app
```

## 3. Find your way around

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

## 4. Follow the code style

- Match the code around your change. Indent with 4 spaces, and aim for lines of up to 120 characters.
- Use only Apple's frameworks. Eva has no third-party packages.
- Keep comments short and say why, not what.
- Write tests with Swift Testing (`@Test` and `#expect`). Use fakes for the model, input and audio.
- Put new behaviour behind a setting that is off by default. See `takeoverEnabled` in `Sources/EvaCore/Config.swift`.
- Never commit API keys, signing keys or unedited traces.

**Safety changes need extra care.** A change that touches the confirmation prompt, the stop key, or what Eva may click needs tests and a clear explanation of the effect.

## 5. Open a pull request

Bring your branch up to date, test it and push it:

```sh
git fetch upstream
git rebase upstream/main
swift test
git push -u origin my-change
```

Then open a pull request against `main`. Keep it to one change, and say what changed, why, and how you tested it. CI builds Eva and runs the tests, which must pass before a merge.

## Report a bug

Use the [bug report form](https://github.com/Sumeet138/eva/issues/new?template=bug_report.yml). The trace of the latest run helps a lot. It is in `~/Library/Application Support/Eva-Computer/logs/latest-trace.md`. It can contain your request and text from your screen, so read it and remove anything private before you attach it.

## License of contributions

Eva is licensed under the [GNU AGPL](LICENSE), version 3 or later. By submitting a contribution, you agree to license it under the same terms, and you confirm that you have the right to do so. You keep the copyright to your work.

If you include code or art from somewhere else, say so in the pull request and credit it in [Assets/CREDITS.md](Assets/CREDITS.md). Its license must be compatible with the AGPL.
