# CLAUDE.md

Guidance for Claude Code and other agents working in this repository. Keep it short and true. If a command or path here is wrong, fix it in the same commit you noticed it.

## What this is

Decimal is an accounts-payable product. A bill arrives by upload or forwarded email, a model extracts it into structured fields, a person checks it and picks a category for each line, an approval flow routes it, and the moment it is approved it is posted to QuickBooks Online as a bill (the payment is recorded against it when it is paid).

**Built and live:** extraction, bill review, GL coding, the approval engine with its Flow Builder and policies, roles, QuickBooks sync, inbound email, the agent test bench, and the exception agent (it investigates duplicate flags and recommends a resolution; a person confirms).

**Frozen:** payment execution (Squads treasury on Solana, USDC). The code is wired and tested but has not been developed since mid-August 2026, and no real payment has ever executed. Do not extend it, and do not describe it as working, without a product decision.

## Read before you build

| Doing this | Read this first |
|---|---|
| Anything non-trivial | `docs/ARCHITECTURE.md` |
| Creating or editing any page | `frontend/src/pages/PAGE-PLAYBOOK.md`. Mandatory. |
| Verifying a change in the browser | `TESTBENCH.md`, then `node scripts/drive/drive.mjs help` |
| Generating test invoices | Hand it to the `invoice-agent` (`.claude/agents/invoice-agent.md`), which follows `TESTING-INVOICES.md` |
| Looking for the next thing to build | `docs/OPEN-WORK.md` |
| Resuming payment work | `docs/reference/` |

## Commands

Run from the repo root. These are the whole surface. Check `make help` if in doubt.

| Command | What it does |
|---|---|
| `make dev` | Postgres, API on `:3100`, frontend on `:5174`, against `usdc_ops_local` as the dev role. The first run moves that role to this machine's own password. |
| `make bench` | Background hot-reloading stack for agents: API `:3200`, frontend `:5274`, database `usdc_ops_bench` as the agent role, fake Squads chain. |
| `make test` | API typecheck, API tests against `usdc_ops_test` as the agent role, frontend build. |
| `make verify` | Before committing UI work: every flow in `scripts/drive/flows/` and the route smoke on the bench, then `make test`. |
| `make test-one FILE=tests/x.test.ts` | One API test file against `usdc_ops_test`, for iterating. `make test` still gates a commit. |
| `make reset` | Wipes dev and bench data. Schema stays. |
| `make stop` | Stops everything including Docker. |
| `make help` | Lists the above. |

`make bench-stop` stops only the bench and leaves `:3100` and `:5174` alone. `dev` and `bench` run side by side on purpose.

**Run API tests only through `make test` or `make test-one`.** The tests truncate every table, and importing Prisma loads `api/.env`, which points at the dev database: a direct run once wiped it. Any test process now refuses a database whose name doesn't end in `_test` (`assertTestDatabase` in `api/src/infra/prisma.ts`), so a direct `tsx --test` or `npm test` fails instead. The make targets also blank `OPENAI_API_KEY`, `ANTHROPIC_API_KEY` and the Xero app's keys, so a test that doesn't script the model can't call the real one and spend money, and one about Xero can't use the real app.

**Never touch `:3100`, `:5174` or `usdc_ops_local` from an agent session.** That is the human's stack. Use the bench.

## Rules that are easy to get wrong

- **The schema is SQL-first.** Edit `postgres/init/*.sql`, keep every file idempotent because they re-run on every startup, then update `api/prisma/schema.prisma` to match. There are no Prisma migrations.
- **The `approval` schema is outside Prisma on purpose.** Reach it only through raw SQL in `api/src/approvals/store.ts`.
- **Money is bigint minor units.** USDC raw is dollars × 10^6. Never floats.
- **Validate JSON payloads with Zod** at the boundary.
- **A response a page reads is typed once, in `api/src/contract/`.** The frontend imports it from there and `checks.ts` proves the API sends it. Change what an endpoint returns and its contract type in the same commit; a new call in `frontend/src/api.ts` goes on the contract.
- **ESM imports use `.js` extensions** even in `.ts` source.
- **Frontend:** the redesign is under way. A redesigned page is a `.ui` root styled only from `frontend/src/styles/ui/` and built from `frontend/src/kit/`; see the Frontend section of `docs/ARCHITECTURE.md`. Copy the closest page's shape from `PAGE-PLAYBOOK.md`. A page still in the old system keeps `frontend/src/styles/decimal/`: don't extend it, redesign it. Either way, grep before typing a class name and never hardcode colours, spacing or fonts. Text fills its container, so no `max-width` on prose. The look is a clean institutional bank, never crypto neon.
- **Product vocabulary:** "bill", "approval", "approvers", "team members", "Category". Never "multisig", "vote", "wallet" or "GL code" in operator-facing copy. A bill is a `PaymentOrder` only in code.
- **Approvals never auto-deny.** Overdue tasks escalate. A rejected bill goes back to review and is never terminal.

What enforces each rule. "Nothing" is a known gap. When the same mistake is corrected twice, add a check and name it here rather than adding another line of prose.

| Rule | Enforced by |
|---|---|
| Tests only touch a `*_test` database | `assertTestDatabase` (`api/src/infra/prisma.ts`), proved by `api/tests/test-database-guard.test.ts` |
| Tests never call a real model or the real Xero app | `make test` and `make test-one` blank the keys. A direct run against `usdc_ops_test` doesn't. |
| SQL files are idempotent | `make test` re-runs every file on `usdc_ops_test` |
| `schema.prisma` matches the SQL | Nothing. A mismatch shows only as a runtime error. |
| `approval` schema only through `store.ts` | Nothing |
| Money is bigint minor units | Stored columns are `BIGINT`. Arithmetic in code: nothing. |
| Zod at the boundary | Nothing |
| Frontend and API agree on what an endpoint sends | `api/src/contract/checks.ts`, in the API typecheck, for the endpoints on the contract. `api/tests/contract-coverage.test.ts` lists every other call in `frontend/src/api.ts` and only lets that list shrink |
| `.js` import extensions in the API | `tsc` with `NodeNext`, in `make test` |
| Tests read only fields that exist | `api/tsconfig.tests.json` typechecks the tests, in `make test` |
| Product vocabulary, hardcoded colours, em dashes in copy | `api/tests/frontend-rules.test.ts`, over every `.tsx` except the pages listed as not yet redesigned. Other styling rules: nothing. |
| No em dashes in copy the API writes | `api/tests/api-copy-rules.test.ts`, over every string in `api/src` except logs, model prompts and the frozen payment code (each listed) |
| Approvals never auto-deny; a rejected bill goes back to review | `api/tests/approvals-flow.test.ts` ("it never auto-denies", "reject stops the route") |

## Config and secrets

Committed, non-secret config: `config/api.config.json` and `frontend/src/public-config.json`. Secrets live in `api/.env`, which is gitignored. `config.ts` refuses the fake-chain and dev-auth flags in production.

The database passwords are per machine, in `~/.config/decimal/postgres-password.env` (0600, random, made on first use by `scripts/db-password.sh`); no tracked file holds one, and `api/.env` needs no `DATABASE_URL`. `make dev` connects as the dev role `usdc_ops` and moves it to this machine's password the first time (`scripts/db-move-dev-password.sh`). `make bench`, `make test` and every database but `usdc_ops_local` use the agent role `usdc_ops_agent` (`scripts/db-agent-role.sh`), so an agent never needs or changes the dev role's password. Run `docker compose` only through `scripts/compose.sh`, which loads the file. See Runtime in `docs/ARCHITECTURE.md`.

Dev sign-in for testing: the `/dev-login` page, or `POST /auth/dev/seed` (with `DEV_AUTH_SECRET` from `api/.env`) to build a team and get a session per person. A seeded person signs in later through ordinary `POST /auth/register` with any password: a passwordless `@dev.decimal.test` account claims it on first use. Only `@dev.decimal.test` addresses work.

`synthetic_data/` and `outputs/` are gitignored, except the setup-eval generator (`synthetic_data/setup-eval/generate.mjs`, `xero.mjs`, `lib/`), whose source is tracked so its fixtures can be rebuilt. Never commit regenerable fixtures or pitch material.

## Working agreement

- Commit as you go. Commits are part of done. Do not accumulate uncommitted work.
- Verify every UI change yourself before committing it: drive it on the bench with `scripts/drive` and, for anything a person will see or act on, have the `verifier` agent judge it, as `TESTBENCH.md` describes. Never hand Zaid a brief to run, except a real sign-in to Intuit or Xero.
- When you change how a subsystem works, update its section in `docs/ARCHITECTURE.md` in the same commit.
