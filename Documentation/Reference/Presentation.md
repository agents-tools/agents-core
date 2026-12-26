# Repository Presentation

The README introduces the Swift libraries through a working example.
The organization catalog supplies the title and About sentence for the social card.

## Header

The linked [framework logo](../../.github/assets/logo/logo.svg) is generated
from the `core` icon entry in the [organization DESIGN][design]. Static badges
use its `ink` token for the value background and `social-preview-muted` for
the label background.
CI uses the workflow's live status badge. Badge labels and links derive from
`.github/workflows/ci.yml`, `Package.swift` and `LICENSE`.

The static badges use Shields' query-form endpoint. The README checker's badge
URL checks cover its path-form endpoint, so also inspect the served SVG
`aria-label` and fill colors against the manifest, license and DESIGN when
changing this header. Keep the order CI, Swift, platforms, license.

## Quick Look

The README example links a live local skill for Codex in project scope. Start
with a fresh project containing this `skills/review/SKILL.md`:

```markdown
---
name: review
description: Review code for correctness and maintainability.
---

# Review

Check the proposed changes against their requirements.
```

Validate the exact README snippet in a scratch SwiftPM executable under the
checkout's ignored `.build/presentation/consumer/` directory. Its manifest uses
Swift tools 6.3, a macOS 15 minimum, and `.package(path: "../../..")` to depend on
this checkout. Add the `KagomeCore` and `KagomeSkills` products to the executable
target; the local dependency's package identity is the checkout directory's
name.

Copy the Swift block under `Quick look` verbatim into the executable source.
Build with `swift build --package-path .build/presentation/consumer`, then run
that executable with `.build/presentation/project/` as its working directory,
containing the skill fixture above. Unset `CODEX_HOME`, `CLAUDE_CONFIG_DIR`,
`XDG_CONFIG_HOME`, `XDG_STATE_HOME` and `XDG_CACHE_HOME` when running it.

The expected stdout is `review` followed by a newline. Verify that
`.agents/skills/review` in the scratch project links to `skills/review` and that
`facet.yaml` and `facet.lock` record the selection. Remove
`.build/presentation/` after validation.

[design]: https://github.com/kagome-sh/.github/blob/master/DESIGN.md

## Social preview

Regenerate and check the [social preview](../../.github/assets/social-preview/social-preview.png)
with the organization's DESIGN, fonts and `profile/catalog.json` from the same
revision. Select the `core` entry and its light-page icon.
