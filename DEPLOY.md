# Deploy & staging

The app is a single static `index.html` served by **Cloudflare Workers (static
assets)**. Cloudflare's Git integration **auto-deploys the production branch
(`main`) to the live site on every push** — there is no build step.

Because a push to `main` goes straight to production for every group, use the
staging flow below for anything non-trivial.

## Branches

| Branch    | Purpose                          | Where it lands                     |
|-----------|----------------------------------|------------------------------------|
| `main`    | production                       | https://summer-ttu-gantt.ece26.workers.dev |
| `staging` | verify before release            | Cloudflare **preview URL** (see below) |

## Everyday flow

```bash
git switch staging
git merge main          # start from what's live
# ...make changes...
npm test                # runs the syntax gate + unit tests (see below)
git commit -am "..."
git push origin staging # CI runs; Cloudflare builds a preview URL
# verify on the preview URL, then release:
git switch main
git merge staging
git push origin main    # goes live
```

## The safety net (`npm test`)

`npm test` runs two gates and is what CI runs on every push and PR
(`.github/workflows/test.yml`):

1. **`scripts/check-html.mjs`** (via the `pretest` hook) — extracts every inline
   `<script>` from `index.html` and syntax-checks it. Catches the class of typo
   that would otherwise ship a blank-white-screen to production.
2. **vitest** (`src/logic.test.js`) — unit tests for the canonical business
   logic in `src/logic.js` (budget/EVM math, hours attribution, critical path,
   the strong-passcode policy, dashboard stats).

Run it locally before every push. Keep `src/logic.js` in sync with the mirrored
inline copies in `index.html` (each side is commented as mirrored).

## One-time Cloudflare setup (dashboard — owner action)

To make `staging` produce a preview URL instead of nothing:

1. Cloudflare dashboard → **Workers & Pages → `summer-ttu-gantt` → Settings →
   Build / Git integration**.
2. Confirm **Production branch = `main`**.
3. Enable **preview URLs / non-production branch builds** so pushes to `staging`
   publish a versioned preview you can open before merging to `main`.

Optional but recommended — **GitHub branch protection** on `main`
(Settings → Branches): require the `tests` check to pass before merging, so a
red CI run can't reach production.

## Rollback

Cloudflare **Workers & Pages → Deployments** lists every deploy; promote a prior
one to roll back instantly. (Data is separate — it lives in Supabase.)
