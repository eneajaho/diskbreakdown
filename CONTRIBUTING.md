# Contributing to DiskBreakdown

Thanks for helping. DiskBreakdown moves people's files, so safety comes before features.

## Set up

```bash
brew install xcodegen
xcodegen generate
xcodebuild test -project DiskBreakdown.xcodeproj -scheme DiskBreakdown -destination 'platform=macOS'
```

`DiskBreakdown.xcodeproj` is generated. Edit `project.yml`, not the project file.

## Ground rules

- **No third-party dependencies.** DiskBreakdown uses only Apple's frameworks.
- **Swift 6 with strict concurrency.** The project must build without warnings.
- **New cleanup locations and project-folder rules need a test** in `DiskBreakdownTests/SafetyTests.swift`. The test should show that the location is found, that `SafetyGuard` accepts what it should remove and refuses anything around it, and which safety level it gets.
- **Never weaken a refusal** in `SafetyGuard` or the protected trees without an issue explaining why first.
- **Removing means moving to the Trash.** Don't add code that deletes for good or runs a shell.
- **Keep copy plain and short.** Every location says what it is, what happens if you remove it, and how safe that is.

## Pull requests

- Keep each pull request to one change.
- Explain why the change is needed.
- For UI changes, add before and after screenshots in light and dark mode.
- The test workflow must pass.
