# Digitalent job board

[Demo](https://jobs.digitalent.cloud/)

## To run the project:

1. Install node.js and npm ([instructions](https://docs.npmjs.com/downloading-and-installing-node-js-and-npm))
2. Open terminal in the root directory of the project
3. Run `npm run dev`

## To create a custom board:

1. Fork the repository
2. Replace the graphics and fonts in `/public` folder, leaving the names of the files intact.
3. Edit the `public/customBoard.json`
4. Host the project (f.e. with netlify.com)

[The Open API specification](https://app.swaggerhub.com/apis-docs/filipkowal/jobs/1.0)

## Checks

- `npm run check`: typecheck, lint, then the production build (which first runs the unit
  tests and fetches the job data from the Digitalent API)
- `npm run test:e2e`: Playwright against `npm run dev`, with live job data. Requests that
  would send an application or a referral are mocked.

## Monthly dependency upgrades

`.github/workflows/monthly-upgrade.yml` runs on the 1st of each month (or by hand from
the Actions tab, optionally as a dry run) on a new `bot/deps-…` branch from `testing`.
Three Claude Code sessions (Claude Opus 5.5), each starting with a fresh context:

1. **Upgrade** the dependencies (`.github/upgrade/playbook.md`), then the checks above run.
2. **Review and improve** step 1's work (`.github/upgrade/review.md`), then the checks run
   again.
3. **Final check**, read-only, with the closest look at step 2's changes
   (`.github/upgrade/final-check.md`). It approves or rejects.

The workflow pushes to `testing` only if the checks pass and step 3 approves; it never
touches `main`. Every run opens an issue assigned to the repository owner with the
report, the review notes, the final check, the cost and a test checklist for the
[`testing` preview](https://jobs-git-testing-filipkowals-projects.vercel.app/).

The sessions can't push, can't change the tests, the workflow, the security and Sentry
setup (`next.config.js`, `proxy.ts`, `instrumentation.ts`, `sentry.*.config.js`) or
their own configuration; a run that changes those is not pushed. Changes to those are
for people to make. If `next dev` rewrites `AGENTS.md` during a session, the workflow
puts it back and says so in the issue.

Setup: the repository secret `ANTHROPIC_API_KEY` (or `CLAUDE_CODE_OAUTH_TOKEN` from
`claude setup-token`). The workflow file must be on `main` for the schedule and the
Run button to appear.
