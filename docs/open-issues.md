# Open issues

The renderer's systems are all built; these are the problems still showing up, mostly in Flashback exports.
One session per issue: start it from its entry here, and update the entry (status, what was ruled out) before
the session ends. Fixed issues move to "Done" with the commit.

Last updated 2026-12-17.

## How to reproduce export problems

- **Replay:** `run\flashback\replays\village_walk.zip` (Test8 was exported from it, starting at tick 0, so
  *seconds × 20 = tick*: 55 s ≈ tick 1100, 62 s ≈ tick 1240).
- **Script:** `.\gradlew.bat runClient "-PbvScript=<file>"` with lines such as
  ```
  wait 5
  replay C:\Users\PC\bedrock-visual-port\run\flashback\replays\village_walk.zip
  wait 25
  export <folder> <startTick> <endTick> <width> <height> <fps>
  wait 2
  quit
  ```
  Useful toggles before an `export` line: `view <debug view>`, `lighting off` (vanilla),
  `exposure lock`, `taa off`, `rtshadows off`, `rtemissive off`, `clouds off`, `smoothplayer off|on`.
- **Settings used for Test8** (`run\config\bedrockvisuals\settings.json`): traced shadows, sunRadius 0.27,
  light replace, bounce and sky bounce on, 16 export sub-frames.
- One game at a time; never stop the game while it's starting (it falls back to OpenGL).

## Export quality (from Test8)

### 1. One-frame brightness flash near 62 s
**Status:** open, cause unknown.
**Seen:** a single frame at about tick 1240–1242 (≈ 62 s; the 60 fps re-export puts it at frame 9 of ticks
1238–1246). The house wall, roof underside and window right beside the camera get ~40% brighter for that
one frame; the tree and dark ground lift slightly; the sky doesn't change. Probably the "then it gets
brighter" moment the user saw at 1:02.
**Ruled out** (each by re-exporting those ticks): camera position and rotation (logged, smooth); sun/moon
handover (the moon is the light, all colours smooth); exposure (locked, still flashes); volumetric fog; clouds;
TAA; traced shadows; RT emissive light (smaller flash, still there); reflection probe (no recapture during
those frames); freezing the block-light volume. The G-buffer debug views (albedo, normal, light, shadows) change
smoothly. With `lighting off` there's no flash, so it's in this renderer.
**Clues:** it lands on a tick boundary; the flash frame is slightly sharper than its neighbours; the
local-exposure view shows radial streaks from the top-left in that frame only.
**Next:** a debug view that shows each lighting term alone (sky fill, specular/probe, bounce, block light,
ambient) to see which one jumps; then look for what the replay changes on that tick (block or light update
near the camera, a section rebuild).
**Note:** temporary instrumentation for this (lines marked `// DBGFLASH`: a per-frame log in
DeferredRenderer, `fog off` and `lvfreeze on` script commands) is uncommitted in the working tree. Keep it
while hunting; remove before committing.

### 2. Crop lighting flicker around 55 s
**Status:** open. Re-exports look a little better than Test8 but still flicker (user, 2026-12-03).
**Repro:** ticks 1088–1104 at 1080p/60 fps (`export-checks\crops.mp4` on the Desktop checkout).
Variants with `rtemissive off` and `rtsun 0` looked similar. A frame-vs-neighbours noise metric can't tell
flicker from camera motion over the detailed crops, so judge by eye or with a locked camera.

### 3. Shadow "cascade" sweeping across the land at sunrise (~1:02)
**Status:** not reproduced. The 960×540 sunrise re-exports (ticks 1200–1300) don't show it; it may need full
resolution. Holding the light direction per frame instead of in 0.2° steps made no visible difference
(change reverted; copy was kept as `ShadowPass.java.fix` in an old scratchpad). Shadows on block corners
flashing as the sun rises were reported in the same stretch.

### 4. Player movement in replays not smooth
**Status:** open. Test8 already had player smoothing (427c132). Re-exports of ticks 1234–1246 with smoothing on
and off show no hitch, but Test8 frame 3720 (62.017 s) has a one-frame camera/house jump. Possible cause: the
recording itself (made with the renderer running). Test: the user records a short walk with deferred lighting
off and exports it.

## Distant Horizons and far terrain

### 5. Dark blue walls past the loaded-chunk edge
**Status:** open, paused 2026-11-30. While flying over water, dark strips appear just past the chunks Sodium
draws (in the water debug view: mostly magenta, DH water shaded dark with no reflection). Only the user's own
play reproduces it, not a fresh load. Method: a capture script (screenshot + quick debug views every few
seconds) while the user flies, noon, clock frozen. Reason colours for it are uncommitted in `deferred.fsh`
(lines marked `// DBG`); remove before committing that file.

### 6. LOD terrain flickers and is brighter than loaded chunks
**Status:** open, low priority (user, 2026-11-30). DH terrain flickers differently each frame and is much
brighter than the Java chunks beside it.

## Reflections

### 7. Water reflects the block above the camera
**Status:** open, deferred. With the head under a block over the lake near (-315, 85, 143), the water mirrors
that block instead of the clouds: the reflection probe is captured at the camera, so whatever is next to the
camera dominates it. Related: far (DH) water uses the blurry probe where it should use screen-space
reflections; the probe was meant only for the screen's edges.

### 8. Reflections briefly missing as chunks load
**Status:** open, not investigated.

## Other

### 9. Cloud flicker
**Status:** open, not investigated.

### 10. Bright light on the edges of shadowed blocks
**Status:** open, deferred. Spot: feet at (-610.7, 141.0, 2.44) in "New World (1)", under the floating stone
build by a glowstone, looking along its underside towards the open side.

### 11. Custom geometry from other mods drawn unlit
**Status:** planned, on demand only. Geometry another mod draws in Minecraft's main pass with its own shaders
lands unlit on top of the image (entity render types are already lit). Fix chosen: let it draw into the
G-buffer. Do it only once it shows up as a real visual problem. See `renderer-overview-for-integrators.md`.

## Done

- Falling water looked like the still surface: 1efa5f0 (Bedrock's water_flow maps on the flowing sprite).
- Dark squares that followed the camera over water: 6734d2c.
