---
title: Handbook writing and page rules
summary: Binding rules for writing, linking, validating, and maintaining canonical pages.
status: current
tags:
  - documentation
  - standards
---

# Handbook writing and page rules

## Writing

Write for developers who may not be native English speakers.
Use short sentences, short paragraphs, plain words, and direct statements.
Define an uncommon term when it first appears.

State facts, rules, limits, and failure behavior.
Do not use marketing language, filler, jokes, or unnecessary adjectives.
Do not use implementation names in the main explanation when ordinary words are clearer.

## Frontmatter

Every canonical page starts with YAML frontmatter.
It has non-empty scalar `title`, `summary`, and `status` fields, and at least one item in `tags`.
The allowed page statuses are `current`, `draft`, and `deprecated`.
Pages created for the handbook use `current` unless their state is genuinely different.

## Linking and ownership

Use relative Markdown links.
Do not use machine-local paths, including `file:` links, home-directory links, drive-letter paths, or paths that begin with `/`.
Every canonical page must be reachable from [the handbook index](README.md), directly or through a linked section index.

Put one full explanation in one owner page.
Other pages give a short statement and link to that owner.
Concept pages link to relevant subsystem pages and decisions.
Subsystem pages link back to the concepts whose behavior they implement.
Decisions link to the canonical pages they affect.

## Page contract

Use these sections when they add useful content:

1. Purpose
2. Behavior
3. Important rules
4. Failure and recovery
5. Limits and unknowns
6. Related pages
7. Source map

Omit sections with no useful content.
Do not publish empty templates.

## Decisions

Use an architecture decision record for a change to a system boundary, safety rule, persistence contract, trust model, or user-visible data meaning.
Do not create one for a small interface choice or a temporary implementation tactic.

Decision records live in `docs/decisions/` and use one global four-digit number sequence.
They add `decision`, ISO `date`, and `decision_status` frontmatter.
The allowed decision statuses are `proposed`, `accepted`, `superseded`, and `rejected`.

Each decision record contains Context, Decision, Reasons, Consequences, Rejected alternatives, Related pages, and Evidence.
Do not silently rewrite an accepted decision when it changes.
Create a later record that supersedes it and link both records.

## Source-map rules

Put implementation links in a final `## Source map` section.
Link stable files, not line numbers.
Historical records may appear as evidence, but the canonical page must state current behavior independently.

## Uncertainty

Describe verified current behavior.
Do not turn an inference into a fact.
Use these labels when they apply:

- **Current:** implemented and supported behavior.
- **Limit:** a known restriction.
- **Unknown:** available evidence is insufficient.
- **Not implemented:** designed or discussed behavior that is absent from the product.

This rule is especially important for device protocol fields, Bluetooth pairing, capture verification, model behavior, and recovery guarantees.

## Maintenance

The handbook is the current source of truth.
Canonical pages win when the two disagree.

Update the relevant section index and [the handbook index](README.md) with every new canonical page.
Run the documentation checker when Markdown files or the checker change.

## Source map

- [Documentation checker](../scripts/check-docs.py)
