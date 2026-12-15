---
description: Keep agents-tools/agents-core's modules, dependency direction and public surface within their boundaries.
---
# agents-core Agent Guide

## Task Route

- Alongside normal Debug tests, run `python3 Scripts/generate-manifest-schema.py --check`
  and strict `swift format lint` with `.swift-format` before handoff; leave
  Release builds and cross-platform matrices to CI unless diagnosing a
  Release-only defect.
- For workflow changes, run `actionlint` on every workflow.
- Community files and templates are organization defaults in
  `agents-tools/.github`; this repository keeps `CODEOWNERS`, the Dependabot
  configuration and workflow callers under `.github/`.

## Module Boundaries

- Keep each target's responsibilities, dependencies and access levels as
  `Documentation/Architecture/Package.md` states, and update it with the
  dependency graph in `Package.swift`.
- Keep package-domain prefixes out of internal target names unless the package
  boundary stops making that context clear.
- Disable automatic maintenance and gc in fixture Git repositories.
