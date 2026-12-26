# Documentation

This directory indexes repository-native documentation for `kagome-core`.

[KagomeCredentials](Architecture/Package.md#kagomecredentials) and
[KagomeUsage](Architecture/Package.md#kagomeusage) have no external SwiftPM
dependencies. Their architecture covers isolated CLI accounts on macOS and
Linux, macOS desktop snapshots, and separate usage caches under
`~/.local/share/kagome/credentials/cli/` and `~/.local/share/kagome/credentials/app/`.

## Areas

- `Architecture/`: current truth for package structure and documentation
  placement
- `Proposals/`: design-in-progress and open alternatives
- `Decisions/`: accepted decisions and rationale
- `Migrations/`: transition and cutover records
- `Archive/`: retired or superseded material kept for record
- `Reference/`: supporting reference material and examples, including
  [presentation reproduction](Reference/Presentation.md) and
  [user source access settings](Reference/UserSourceAccess.md)

The [README logos](../.github/assets/logo/) are generated from the `core` entry
in [the organization DESIGN][design]. The committed
[social preview](../.github/assets/social-preview/social-preview.png) uses the
same logo and is rendered and checked locally with the organization design
toolchain against `kagome-sh/.github`'s DESIGN, fonts and catalog; follow
[the repository inputs](Reference/Presentation.md#social-preview).

Target-level API documentation belongs with the SwiftPM target it documents,
normally under `Sources/<Target>/<Target>.docc/`. Link to those catalogs from
this index when present, but do not move them under `Documentation/` by
default.

## Placement Rules

- Put current canonical guidance in `Architecture/`.
- Put unresolved changes and alternatives in `Proposals/`.
- Put historical records in `Decisions/`, `Migrations/`, and `Archive/`.
- Put supporting reference material in `Reference/`.
- Keep DocC catalogs with their SwiftPM targets.
- Keep GitHub-facing workflow metadata in `.github/`; community files and
  templates use the organization defaults in `kagome-sh/.github`.

[design]: https://github.com/kagome-sh/.github/blob/master/DESIGN.md
