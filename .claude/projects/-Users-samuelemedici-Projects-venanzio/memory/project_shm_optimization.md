---
name: SHM capture optimization
description: XShmGetImage optimization for frame capture — potential 3-5x speedup on capture stage
type: project
---

XShmGetImage (MIT-SHM extension) as a future optimization for the frame capture NIF.

**Why:** Current XGetImage sends 3.7MB per frame over the X11 Unix socket (serialize + socket write + socket read + deserialize). XShmGetImage uses shared memory — Xvfb copies framebuffer directly to a shmem segment that the NIF reads in-place. Eliminates socket transfer and one memory copy.

**How to apply:** Replace `XGetImage` in `native/venanzio_nif/src/capture.rs` with `XShmGetImage`. Requires: `shmget`/`shmat` from libc, `XShmSegmentInfo` setup once per encoder, reuse the same shared buffer every frame (zero allocation). Only works when client and Xvfb are on the same machine (always true in our Docker setup).

**Expected impact:** Capture stage 50-75% faster. On native Linux: 1-3ms → 0.3-0.8ms. Under Docker ARM emulation: proportional improvement.

**Priority:** Low — fine-tuning/optimization. Current bottleneck is Docker ARM emulation, not the capture method. On native x86 Linux the current approach already hits 30fps.
