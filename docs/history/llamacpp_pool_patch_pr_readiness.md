# llama.cpp patch: upstream PR readiness

Assessment (2026-11-28) of `patches/llama-cuda-pool-pinned-only.patch`, the
deployed pinned-only pool. Verdict: **not PR-viable as-is**. Kept as a record
so the reasons are not rediscovered later. No upstream submission is planned.

Context: [inkling_vram_cluttering_issue](inkling_vram_cluttering_issue.md)
describes the problem the patch solves and the measurements. This page only
judges the patch against upstream standards.

## What the patch contains

One 348-line diff doing five independent things:

1. capture tracking: file-scope `thread_local bool g_cuda_capturing`, `is_capturing()`
2. growable pool: `std::vector<ggml_cuda_buffer>` replaces `buffer_pool[MAX_BUFFERS]`
3. no free/invalidate during capture; the OOM path logs and fails instead of flushing
4. deferred frees: `free()` only caches, `cudaFree` moves to `trim()`
5. `trim()` called from `ggml_backend_cuda_synchronize`, with a 2 GiB
   `GGML_CUDA_POOL_MAX_CACHED_MIB` budget

## Blockers

- Does not apply to master. `ggml_backend_cuda_graph_compute` changed
  upstream (`uint64_t graph_key` -> `const void * graph_key`), hunk 10 fails
  against `0fc7e1716`. Needs a rebase before any review.
- Only touches `ggml_cuda_pool_leg`. CUDA builds take VMM by default
  (`common.cuh`, `GGML_CUDA_NO_VMM` default OFF), so NVIDIA sees no change.
  HIP takes `ggml_cuda_pool_leg` because `GGML_HIP_NO_VMM` defaults ON.
  Touching shared pool invariants while leaving the other allocator alone
  invites "why not both, or why not VMM".
- `trim()` frees buffers of streams it never synchronized.
  `ggml_backend_cuda_synchronize` syncs only `cuda_ctx->stream()` and then
  trims pools for all `GGML_CUDA_MAX_STREAMS`. With concurrent streams that
  can `hipFree` memory a forked stream still reads.
- `MAX_BUFFERS` bound removed without replacement. `buffer_pool.emplace_back()`
  grows without limit and `free()` can no longer fail. That is its own design
  review.
- Two sources of truth for pinning: the `pinned` field and `pinned_ptrs`.
  `pinned_ptrs.erase(b.ptr)` in the under-budget trim branch is dead code.
- The invariant stated in the comments is not enforced. `alloc()` skips pinned
  slots only when `!capturing`, so a later capture can adopt a buffer a live
  cached graph owns. Upstream's safety net was exactly the
  `invalidate_cuda_graphs()` call in `free()`-when-full that the patch deletes.
- `g_cuda_capturing` is set and cleared by hand, with a defensive
  `g_cuda_capturing = false;` at function entry and no scope guard. The tree
  already reads capture state from the stream (`cudaStreamIsCapturing`, used
  in `argsort.cu` and `mean.cu`).

## Hygiene

- Raw `getenv`/`strtoull` where the file has `ggml_cuda_env_int`.
- `GGML_CUDA_POOL_MAX_CACHED_MIB` is undocumented; the 2 GiB default is
  hardcoded.
- The patch contradicts its own design note: the issue page says the
  pinned-only policy has "no cap, no env" and "no non-pinned cache-size or
  trim policy", while the code has both.
- Comments are narrative and hard-wrapped, against the project's comment rules.
- No test, no HIP runtime version named for the claimed deadlock, no statement
  on multi-GPU or `--parallel`.

## Minimal shape if it were ever pursued

1. Issue first, with the capture-time alloc failure and the VRAM high-water,
   versions included.
2. One small PR: never sync/free/invalidate inside capture, using stream state
   or a scoped guard, keeping `MAX_BUFFERS`.
3. Separate opt-in PR: deferred frees plus trim policy, single pin
   representation, documented env var, and either `pool_vmm` covered or
   explicitly out of scope.
4. Growable pool only on its own, with a stated bound.

## Local status

The deployed build is fine for this machine (flat ~10.9 GiB over repeated
sessions). The patch file matches the fork commit `3a340bab6` byte for byte,
so nothing is lost if the branches are pruned.
