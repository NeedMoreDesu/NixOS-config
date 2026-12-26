# radiance: migrate source off the dead Codeberg repo

Status: **not implemented** (formed 2026-12-25). The upstream repo is gone and
the current build is broken; the migration source has been located and
verified. This file is transient work state: when the migration lands, move
the durable source-provenance change into `docs/radiance.md` and delete this
file. Do not treat it as documentation.

## What happened (evidence, verified 2026-12-25)

Codeberg changed its Terms of Service to ban **majority-AI-generated code**;
radiance — "heavily guided but majority llm generated" per the r/LocalLLaMA
thread — was hit on **2026-12-24**.

- ToS change commit (linked in-thread):
  `https://codeberg.org/Codeberg/org/commit/71149c7fc95ccfeae36109b5cddca339e4aa1473`
- Thread: "What happened to radiance? Codeberg shows a 404 for the repo"
  (r/LocalLLaMA `1ysq4df`; OP u/div-zero — "the user account is locked or
  removed").
- Nuance from the thread: Forgejo serves the same 404 for *removed* and
  *unauthorized* repos, and several commenters report the repo still loads
  **when logged in**. Do not rely on this — we have no account, the account
  looks locked/removed, and the author is migrating off Codeberg anyway.
- The reddit thread was read directly from reddit.com via agent-browser
  (the live page loads fine; the reCAPTCHA interstitial seen on a cold
  session was transient). The redlib mirror `red.artemislena.eu` works as a
  fallback.

### The author's new home (the actionable lead)

StillDeadcode now self-hosts a **Forgejo** instance:

- **`https://git.radiance.stilldeadco.de`** — Forgejo 15.0.15
  (Gitea 1.22.0-compatible API). "This will be its new home" (u/LightBroom).
- Only public repo under the `radiance` user: **`radiance/radiance-ro`**
  - clone: `https://git.radiance.stilldeadco.de/radiance/radiance-ro.git`
  - description (verbatim): *"Read-only copy of
    codeberg.org/StillDeadcode/radiance, made once on 2026-12-24
    (main = fdf733d9307e, 55 tags). No issues, no pull requests."*
  - **Our pinned commit `ac71a0538be072024d22ee0847165c34c3335b47` is present**
    (verified via the Forgejo API). Tags include **`v2.8.0`** and `v2.13.0`.
  - This is a one-shot **archive snapshot**, not an active development repo.
- **No active/working repo is public yet.** The project site
  `https://radiance.stilldeadco.de/` still links the dead
  `codeberg.org/StillDeadcode/radiance` (stale); the author also ships Docker
  images at `hub.docker.com/r/stilldeadcode/radiance`.

### Community mirrors (fallbacks, not canonical)

- `github.com/asf0/radiance` — offered as a mirror in-thread.
- `github.com/maxexcloo/radiance` — "upstream Codeberg StillDeadcode/radiance
  plus a series of upstream-bound patches" (Linux, RDNA4/gfx1201; updated
  2026-12-20).
- `github.com/adamczhang/Brilliance` — native Windows port (confirms upstream
  is now at 2.13.0); not a Linux source.
- `github.com/jagtesh/radiance` — bare fork.

## Problem

`pkgs/radiance.nix` fetches its source with `fetchurl` from a Codeberg commit
tarball that no longer exists:

```nix
src = fetchurl {
  url = "https://codeberg.org/StillDeadcode/radiance/archive/ac71a0538be072024d22ee0847165c34c3335b47.tar.gz";
  hash = "sha256-N2q13Uq0iyS63IyjFC2usXSjvucAGnHLgiRmbChonVU=";
};
```

- The tarball URL is a hard 404 (repo + account gone).
- The tarball is also no longer in the local nix store — `rebuild.sh` runs
  `nix-collect-garbage` after each build (and `modules/nix.nix` has a weekly
  GC timer); a fetched tarball is referenced by no live generation once its
  build finished, so it was swept.
- The updated `flake.lock` is committed (`4ca93eb`), so even a plain `nyx`
  re-evaluates against the new nixpkgs and re-triggers the radiance rebuild →
  same 404. **The whole system build fails** (radiance → home-manager path →
  toplevel).
- The *running* system is safe: the old radiance outputs
  (`shp35qaa...`, `2wf1337...`) are still valid in the store and referenced by
  the active generation. Nothing is broken until a rebuild succeeds.

## Chosen design

Point `src` at the author's Forgejo archive, **git-based instead of
tarball-based**, pinned to the same commit we already build (no behavior
change).

- **Fetcher:** `fetchFromGitea` (Forgejo/Gitea-native, cleanest) or
  `fetchgit` (universal). Both take a rev + hash and fetch the git tree, so
  the source survives independently of any generated-archive endpoint — which
  is exactly what failed here.
- **Pin:** keep **v2.8.0** (commit `ac71a0538be072024d22ee0847165c34c3335b47`,
  the tree `2.8.0` was tagged from). This restores the known-good build
  byte-for-byte at the source level; `docs/radiance.md` is tuned to 2.8.0.
  A bump to 2.13.0 is a *separate* decision (see Open questions).
- **Wiring:** `home/radiance.nix:5` is
  `radiance = pkgs.callPackage ../pkgs/radiance.nix { };` — `callPackage`
  auto-injects `pkgs` attrs, so adding a fetcher to the function's argument
  list is sufficient. **No caller change needed.** Only `pkgs/radiance.nix`
  changes.
- **Hash:** the git-fetch hash differs from the old `fetchurl` tarball hash
  (different fetch method), so recompute it — `nix-prefetch-git --url
  https://git.radiance.stilldeadco.de/radiance/radiance-ro.git --rev
  v2.8.0` (or pin by commit), or build once with a dummy hash and copy the
  reported one.

### Files (exact)

- `pkgs/radiance.nix`
  - add `fetchFromGitea` (or `fetchgit`) to the function argument list
    (`{ lib, stdenv, fetchurl, ... }` → keep `fetchurl` only if still used,
    else drop it).
  - replace the `src = fetchurl { ... }` block with a git fetch pinned to
    `v2.8.0` / `ac71a053...` + the recomputed hash.
  - update the provenance comment (codeberg.org/StillDeadcode/radiance →
    git.radiance.stilldeadco.de/radiance/radiance-ro, the author's post-
    Codeberg archive).
- On landing: `docs/radiance.md` (source-provenance paragraph around line
  597 that says "builds the upstream commit `ac71a05` (2.8.0)"), and the
  `short_summary.md` docs table if the wording changes.

## Open questions (do NOT bump version or change pin until answered)

1. **Active repo:** where does StillDeadcode actually develop now?
   `radiance-ro` is explicitly a read-only snapshot. Watch
   `git.radiance.stilldeadco.de`, the site changelog
   (`radiance.stilldeadco.de/changelog/`), Docker Hub tags, and
   `stilldeadco.de`. If an active repo appears, decide: migrate to it, or stay
   on `radiance-ro` as the stable archive?
2. **Version:** stay at **2.8.0** (recommended for this migration — restores
   the tuned build) vs bump to **2.13.0** (newer, but a larger change needing
   re-bench/re-validation against `docs/radiance.md`)?
3. **Resilience:** the author's instance is new and self-hosted (single point
   of failure). Do we want a fallback (a GitHub mirror pinned alongside, or a
   vendored source tarball) so a future outage doesn't re-break the build?

## Implementation checklist

- [x] Locate the new upstream home and verify our commit survives
      (done at plan time: `radiance/radiance-ro` on
      `git.radiance.stilldeadco.de`, commit `ac71a053` present, tag `v2.8.0`
      present).
- [ ] Recompute the fetch hash: `nix-prefetch-git --url
      https://git.radiance.stilldeadco.de/radiance/radiance-ro.git --rev
      v2.8.0` (or `--rev ac71a0538be072024d22ee0847165c34c3335b47`).
- [ ] Edit `pkgs/radiance.nix`: add the fetcher to the arg list, replace the
      `src` block (owner `radiance`, repo `radiance-ro`, rev `v2.8.0`,
      computed hash), update the provenance comment.
- [ ] `nyx` (user runs); confirm `radiance-2.8.0` builds (no fetchurl 404) and
      `radiance-qwen4.service` starts.
- [ ] `ai on qwen4` → model serves; sanity-check against the `docs/radiance.md`
      baseline (version unchanged, so output should match).
- [ ] Update `docs/radiance.md` source-provenance; adjust `short_summary.md`
      if needed.
- [ ] Track Open question 1 (active repo); revisit if the author publishes one.

## Testing / procedure

- `nix-prefetch-git` returns a valid `sha256-...` hash (no fetch error).
- `nyx` completes; `nix-store -q --requisites /run/current-system | grep
  radiance-2.8.0` shows the new output.
- `systemctl --user status radiance-qwen4` active; `ai on qwen4` serves a
  completion.

## Rollback

There is no rollback to a working `fetchurl` state — the Codeberg tarball is
permanently 404. The migration *is* the fix. If the new git fetch fails, the
interim unblock is to revert the lock update (`git revert 4ca93eb`) so the
old nixpkgs pin reuses the already-valid store output (`shp35qaa...`), buying
time without a working source URL.