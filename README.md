# macLink

An experimental, native macOS Metal + zero-copy `ScreenCaptureKit` + async IOKit USB userspace display driver prototype for DL-6950 (`0x17e9:0x6000`) USB-C docks.

## Why This Exists

Driving high-resolution ultrawide displays over USB on Apple Silicon does not have to feel heavy or clunky. Existing cross-platform macOS solutions carry significant architectural baggage from Windows-first designs — extra pixel copies, CPU-heavy software paths, high memory footprints, and clunky display management.

**macLink** is an independent engineering proof-of-concept showing what becomes possible when a USB display driver is designed from first principles around native macOS APIs:

- **Zero-copy capture:** `CGVirtualDisplay` → `ScreenCaptureKit` (`IOSurface`) → `MTLTexture` (`MTLStorageModeShared` on Apple Silicon unified memory, cached by `IOSurfaceID` — zero CPU pixel readback).
- **Native Metal compute compression:** Precompiled `.metallib` compute kernel performing Reversible Color Transform (RCT), 3-level 2D Haar wavelet transform, and quantization directly on the GPU, followed by parallel multi-core canonical Huffman entropy coding straight into USB-sized slabs.
- **2-stage overlapped pipeline + zero-copy USB DMA:** Stage 1 (Metal GPU + parallel Huffman) overlaps directly with Stage 2 (32-deep pipelined `WritePipeAsyncTO` from a pre-allocated page-aligned 4 KB DMA ring pool).
- **Native macOS display identity & scaling:** Preserves the monitor's EDID vendor/product/serial so macOS keeps mirroring, arrangement, and Spaces settings across reconnects; advertises aspect-ratio-preserving HiDPI and `1×` scaled resolutions in **System Settings → Displays** (hardware-scaled by `ScreenCaptureKit`), and automatically detects which dock output (`0–3`) has a monitor attached.

### Measured Performance (`3440×1440 @ 100 Hz`, Apple Silicon)

Measured live on an LG Ultrawide `3440×1440 @ 100 Hz` over USB 3.2 Gen 1 (5 Gbps):

| Metric | macLink (Native Metal Type-2) |
|---|---|
| **Memory footprint (RSS)** | **~85 MB** |
| **Metal + Huffman encode time** | **~0.8–3.6 ms / frame** |
| **Async USB bulk OUT submit** | **~0.2–3.5 ms / frame** |
| **Capture / transfer pipeline** | Zero-copy `IOSurface` → Metal → 2-stage overlapped 32-deep async USB |
| **Refresh rate & double-buffering** | `3440×1440 @ 100 Hz`, 2-bank IFB double-buffering with dirty-group bitset tracking |

---

## Important Scope, Clean-Room & Legal Notice

Please read before using or contributing:

- **Independent research prototype:** `macLink` is an independent, clean-room engineering experiment and is **not affiliated with, endorsed by, or supported by Synaptics Incorporated or DisplayLink**. DisplayLink is a registered trademark of Synaptics Incorporated.
- **Zero proprietary code, binaries, or keys:** This repository contains **no** vendor code, firmware, binaries, certificates, or cryptographic keys/secrets.
- **No DRM / HDCP circumvention:** On a cold power-on (after the dock loses power), DL-6950 hardware requires a one-time host-to-chip authentication handshake before its video bulk endpoint drains frames. `macLink` intentionally **does not** implement, bypass, or replicate any HDCP/DRM authentication or extract any licensed keys.
  - Instead, when a cold-powered dock is detected (via pre-flight checks before creating a virtual display, avoiding screen flashes), `macLink.app` can optionally coordinate a brief 4-second launch-and-quit handoff with the user's own installed copy of DisplayLink Manager using standard macOS `NSWorkspace` / `NSRunningApplication` APIs, then take over the unlocked session natively.
- **Experimental status:** Tested primarily on single-head DL-6950 (`0x17e9:0x6000`) hardware on macOS 14+ (Apple Silicon). Use at your own risk.

---

## Architecture Overview

```mermaid
flowchart LR
    VD["CGVirtualDisplay\n(Real Monitor EDID Identity)"] --> SCK["ScreenCaptureKit\n(IOSurface, 5% vsync headroom)"]
    SCK --> TEX["IOSurfaceID -> MTLTexture\n(Zero-Copy Unified Memory)"]
    TEX --> S1["Stage 1: Metal Compute (.metallib)\nRCT + 3-Level Haar + Quant\n+ Parallel Type-2 Huffman -> <=4064B Slabs"]
    S1 -->|"Releases CVPixelBuffer immediately"| S2["Stage 2: 32-Slot 4KB DMA Pool\nPipelined WritePipeAsyncTO (EP 0x08)"]
    S2 --> DOCK["DL-6950 USB 3.2 Gen 1\n2-Bank Double-Buffered Scanout"]
```

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for a detailed breakdown of the pipeline, memory layout, and cold/warm dock handoff design.

---

## Building & Running

### Requirements
- macOS 14.0+ (Apple Silicon recommended; Intel discrete-GPU `.managed` fallback supported)
- Xcode Command Line Tools (`swift`, `xcrun metal`, `xcrun metallib`, `codesign`)
- Screen Recording permission granted to `macLink.app` (macOS System Settings → Privacy & Security → Screen & System Audio Recording)

### Build & Sign the Menu Bar App

```bash
./scripts/build-app.sh
open dist/macLink.app
```

`scripts/build-app.sh` builds `MacLinkApp` in release mode, compiles `Sources/MacLinkCore/Shaders/Codec4Kernel.metal` into `dist/macLink.app/Contents/Resources/MacLinkShaders.metallib`, and signs the bundle with your local Apple Development identity (or ad-hoc `-` if none is found; set `MACLINK_SIGN_ID` to override).

### Menu Bar Controls
- **Live Telemetry Graphs**: 30-second dual-axis sparklines in the dropdown menu for Encode / USB latency (ms) and FPS / throughput (MB/s).
- **Start / Stop Driver**: Connect/disconnect cleanly (puts the monitor into standby on clean stop).
- **Codec**: Submenu choosing between **Metal Wavelet (Recommended)** (GPU-compressed Type-2 `0x40`, up to 100 Hz, low USB bandwidth) and **Uncompressed Raw (Lossless)** (raw 32-bit BGRA `0x03`, 60 Hz cap, high USB bandwidth).
- **HiDPI (Retina Scaling)**: Toggle `2×` Retina HiDPI vs. native `1×` scaling (with scaled resolutions available in macOS System Settings → Displays).
- **Refresh Rate**: Submenu populated from the monitor's EDID native timings (Auto selects the highest timing within DL-6950 link limits, plus any EDID rates like `100 Hz` / `85 Hz` and a guaranteed `60 Hz` fallback).
- **Auto-Handoff Cold Dock**: Default on; automatically hands off from a running DisplayLink Manager or briefly launches it for 4s on a cold-powered dock.

### CLI Tool & Benchmarks

```bash
# Read-only USB inspection (safe while another driver owns Interface 0)
swift run maclink inspect

# Benchmark the Metal wavelet/quantization + Huffman encoder offline (no dock required)
swift run -c release maclink bench-codec4 --width 3440 --height 1440 --frames 20

# Run unit tests (104 tests, no physical dock required)
swift test
```

---

## Project Layout

- `Sources/MacLinkCore/` — Core library: Metal compute encoder (`Codec4Encoder.swift`, `Shaders/Codec4Kernel.metal`), zero-copy capture (`VirtualDisplayCapture.swift`), 2-stage pipeline (`AsyncDisplayPipeline.swift`), IOKit USB transport (`USBDisplayDevice.swift`), wire framing (`DL3Packet.swift`, `DL3RPC.swift`, `DL3VideoBlocks.swift`), session & handoff policy (`MacLinkSession.swift`, `DisplayLinkHandoff.swift`, `TelemetryHistory.swift`).
- `Sources/MacLinkApp/` — Lightweight `LSUIElement` menu bar application (`MacLinkAppMain.swift`).
- `Sources/maclink/` — CLI tool for USB inspection, offline Metal benchmarking, and diagnostics (`main.swift`).
- `Tests/MacLinkCoreTests/` — Unit test suite covering encoding bit-exactness, 2-stage pipelining, dirty-group bitsets, wire framing, and handoff state machines.
- `scripts/build-app.sh` — Release app bundler, `.metallib` compiler, and codesign script.
- `docs/ARCHITECTURE.md` — Technical architecture and design notes.

## License

MIT — see [LICENSE](LICENSE).
