# Project SD-authoring overrides

> This file is committed with the project. It is read by the sd-author agent at the
> start of every run, on top of the base agent prompt. Add team-specific rules here.
> Append learned rules via: `node flow-tools.cjs learn --note "<rule>" [--category writing|always|pitfall]`

## Stack & conventions

- Stack: (not set — update config.json → stack)
- FR prefix: FR-  · TC prefix: TC-  · Error code prefix: ERR_

## Always include (per team)

<!-- List sections/fields your team always wants in every SD, e.g.:
- Always include audit_log section in §7 DB Design
- Always add X-Request-Id header in API endpoints
-->

## Known pitfalls

<!-- Document recurring mistakes or things sd-author tends to get wrong for this project: -->

## Code review checklist (project-owned)

> Generic checklist — add or remove items to match your team's standards.
> Stack-specific anti-patterns belong in config.verify.forbiddenPatterns, not hardcoded here.

- [ ] No secrets or credentials committed (passwords, tokens, API keys)
- [ ] Errors handled, not swallowed (no silent catch blocks without logging)
- [ ] No debug or forbidden patterns (see `config.verify.forbiddenPatterns`)
- [ ] Tests cover the acceptance criteria (§5.1 FR / §13.2 TC in SD)
- [ ] Public interfaces documented (method/API contract matches SD)

> Add YOUR stack's anti-patterns here
> (e.g. Java: no .block() in reactive code; Node: no console.log in prod; Python: no pdb.set_trace() committed).

## Learned rules (appended by spec-flow learn)

<!-- Rules below are appended automatically via: flow-tools.cjs learn --note "..." -->
