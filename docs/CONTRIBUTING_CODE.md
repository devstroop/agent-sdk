# Contributing Code (Architecture Additions)

- Module placement follows MODULE_MAP.md layers.
- Interface-first: runtime imports interfaces, not concrete providers/tools.
- No concrete imports in runtime core.
- Doc comments on all new public functions.
- Return error unions; no panics on invalid input.
- Preserve talk-first: discuss before >50 lines.