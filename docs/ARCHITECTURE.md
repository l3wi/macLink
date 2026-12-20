# macLink Architecture

This document describes the engineering architecture of `macLink`: a native macOS userspace display pipeline built on `CGVirtualDisplay`, `ScreenCaptureKit`, Metal compute shaders, and asynchronous IOKit USB bulk transfers.

---

## 1. End-to-End Frame Pipeline

```mermaid
flowchart TD
    A["CGVirtualDisplay\n(Monitor EDID Identity & Modes)"] --> B["ScreenCaptureKit (SCStream)\n32-bit BGRA IOSurface\nqueueDepth=3, 5% vsync headroom"]
    B --> C["ZeroCopyScreenCapture.Output\nDirect CFArray dirty-rect parse\n8-entry IOSurfaceID -> MTLTexture cache"]
    C -->|"Skip explicit 0-damage frames"| D["DL3AsyncTransferQueue (Stage 1: encodeQueue)\nDirtyGroupGrid bitset (608B @ 3440x1440)"]
    D --> E["Metal Compute (MacLinkShaders.metallib)\nRCT + 3-Level 2D Haar + Quantization\nSingle exact-sized shared MTLBuffer"]
    E --> F["Parallel Type-2 Huffman (<=6 slices)\nWrites <=4064B DL3DataBlock slabs directly\nAppends 0x05/0x04/0x0c trailer & flips bank"]
    F -->|"Releases CVPixelBuffer immediately"| G["DL3AsyncTransferQueue (Stage 2: usbQueue)\nVideoDMABufferPool (32 x 4096B page-aligned)"]
    G --> H["DL3USBTransport\nStamps 16B DL3 header in-place\n32-deep WritePipeAsyncTO (lock released)"]
```

### Why It Is Fast and Light (~85 MB RSS, <1 ms Encode, <1 ms USB)

1. **Zero-copy GPU input (`VirtualDisplayCapture.swift`)**
   - `ScreenCaptureKit` delivers `CMSampleBuffer`s backed by `IOSurface`.
   - On Apple Silicon unified memory, `ZeroCopyTextureWrapper` wraps each `IOSurface` directly into an `MTLTexture` (`MTLStorageModeShared`; `.managed` fallback for discrete-GPU Macs) with zero pixel copies.
   - Wrappers are cached by `IOSurfaceGetID` (8-entry LRU) so steady-state 100 Hz capture does not allocate `MTLTextureDescriptor`/`MTLTexture` objects per frame.
   - `SCStreamConfiguration.minimumFrameInterval` uses a 5% headroom (`950 / (fps * 1000)`) to avoid WindowServer vsync beat-frequency drops at 100 Hz, and explicitly locks capture dimensions to the target hardware timing so Display Mirroring or HiDPI scaling cannot overflow framebuffer banks.

2. **Precompiled Metal Compute Kernel (`Shaders/Codec4Kernel.metal` + `Codec4Encoder.swift`)**
   - `scripts/build-app.sh` precompiles `Codec4Kernel.metal` via `xcrun metal`/`metallib` into `Contents/Resources/MacLinkShaders.metallib` (8 KB), keeping the ~50 MB runtime Metal LLVM compiler out of `MacLinkApp`'s address space.
   - Each GPU thread transforms one 8×8 pixel tile:
     - **Reversible Color Transform (RCT):** `Y = (R + 2G + B) >> 2`, `Cb = B - G`, `Cr = R - G` (integer add/shift only).
     - **3-level 2D unnormalized Haar wavelet** with quadrant-major Level-1 ordering.
     - **10-band subband quantization** (round-half-away-from-zero) and trailing-zero count computation.
   - A single exact-sized `MTLBuffer` slot avoids redundant 2× GPU memory reservations.

3. **Zero-Copy Slab Entropy Coding & 2-Stage Overlap (`Codec4Encoder.swift`, `AsyncDisplayPipeline.swift`)**
   - Because each `64×16` Type-2 tile group resets its DC predictor independently, frames with `>= 64` dirty groups are Huffman-encoded in parallel across contiguous slices using `DispatchQueue.concurrentPerform`.
   - `SlabBitWriter` writes each group's 3-byte `DL3DataBlock` header, 9-byte Type-2 header, and LSB-first canonical Huffman bitstream straight into `<= 4064B` packet payload slabs — eliminating intermediate `[DL3DataBlock]`, `[PipelineTileGroup]`, and `Data.subdata` copies.
   - `DL3AsyncTransferQueue` splits work across `encodeQueue` (Stage 1) and `usbQueue` (Stage 2), releasing the retained `CVPixelBuffer` immediately after Stage 1 so `ScreenCaptureKit`'s 3-surface pool never starves while Frame N is in flight over USB.
   - Superseded frames merge into a fixed **608-byte `DirtyGroupGrid` bitset** (`64×16` cells) rather than a single bounding box, preventing opposite-corner UI updates from triggering full-screen drop spirals.

4. **2-Bank Double-Buffering & 256 px DRAM Super-Blocks (`MacLinkSession.swift`)**
   - Framebuffer writes alternate between Bank 0 (`0x0000_0000`) and Bank 1 (`0x0200_0000`) with `prevDirty ∪ curDirty` tracking so both banks stay coherent across `0x05 PresentFrame` flips.
   - Horizontal damage spans snap to 256-pixel super-block boundaries (`4 × 64 px` Type-2 groups) to match hardware DRAM write granularity.

5. **Pooled Async IOKit USB DMA (`USBDisplayDevice.swift`, `DL3Packet.swift`)**
   - `VideoDMABufferPool` pre-allocates 32 × 4096-byte page-aligned DMA buffers (128 KB total) and 32 reusable callback contexts.
   - `DL3Packet.writeDataOut(..., into:)` stamps the 16-byte DL3 `DATA` header and 16-byte alignment padding directly into a free DMA slot, then submits `WritePipeAsyncTO` with the condition lock **released** across the kernel syscall.
   - Waiter-gated signaling avoids redundant `pthread_cond_signal` calls on every URB completion, and `AsyncVideoEventLoop` runs inside an `autoreleasepool` with clean abort/stall recovery (`AbortPipe` + `ClearPipeStallBothEnds`).
   - All hot-path dispatch queues use `autoreleaseFrequency: .workItem`.

---

## 2. Cold-Boot Hardware State & DisplayLink Manager Handoff

DL-6950 hardware gates its video bulk pipe (`EP 0x08`) until a one-time host-to-chip authentication handshake completes after dock power-on. That unlocked state persists in dock RAM while the dock remains powered, even after the official driver exits.

To stay strictly clean-room (no DRM/HDCP reimplementation or key extraction) while keeping daily ergonomics seamless, `MacLinkApp` implements a zero-flash pre-flight check (`DisplayLinkHandoff.swift`, `MacLinkSession.swift`, `MacLinkAppMain.swift`):

1. **Running DisplayLink Manager takeover:** If DisplayLink Manager already holds USB Interface 0, `DisplayLinkHandoffPolicy.warmWaitRemaining` checks whether both the process and dock attachment have been live for at least 4 seconds. If already warm, `macLink` quits DisplayLink Manager immediately, polls until Interface 0 is free, and takes over in ~1 second.
2. **Cached warm boot epoch (`RPC 0x73`):** `RPC 0x73` reports the dock's 1 MHz 32-bit microsecond uptime counter (wrapping every ~71.58 minutes). Once real frames stream, `macLink` caches the dock's estimated boot epoch per serial number (expiring after 12 hours and compared modulo the 32-bit wrap period) so app restarts and sleep/wake skip probing entirely.
3. **Zero-flash pre-flight cold check:** Before creating `CGVirtualDisplay` or sending `SetMode`, a freshly hotplugged boot (`uptime < 15s` with a new boot epoch) is classified as cold in ~1 ms; an unknown boot runs a ~3 ms synchronous 64 KB drain test on `EP 0x08`. If cold, `macLink` closes USB without ever creating a virtual display (zero screen flashes), briefly launches the user's installed DisplayLink Manager in the background for 4 seconds, quits it cleanly, and starts streaming natively.
4. **Hardened fault recovery:** Post-Frame-1 transfer failures and persistent keepalive failures trigger automatic recovery bounded by a rapid-fault circuit breaker; clean shutdowns blank and disable the head (`0x2f`, `0x2e`, `0x0b`) so the monitor enters standby instead of freezing the last frame.
