# Security

DiskBreakdown moves files to the Trash. A bug that lets it offer, select or move something it shouldn't is a security issue, even if the Trash can still get the file back.

## Report a problem

Please report it privately through **Security → Report a vulnerability** on this repository, not in a public issue. Include:

- the macOS version and DiskBreakdown version (DiskBreakdown → About DiskBreakdown)
- the path DiskBreakdown offered or moved, and which location or rule listed it
- how to reproduce it, if you can

You'll get a reply within a week. A confirmed problem gets a fix and a release, and you'll be credited unless you'd rather not be.

## In scope

- Anything outside a location's allowed folder being offered or moved.
- Protected folders (credentials, iCloud Drive, Photos libraries, `.git` contents, Keychains…) getting past `SafetyGuard`.
- DiskBreakdown running a program it shouldn't, for example through a repository's git config.
