# Bedrock Visuals: how the renderer works (for projects that want to hook into it)

This explains what Bedrock Visuals is, how a frame is drawn, and how another mod can work with it. It is
written for a project that wants to use the renderer. It was written from the code on the
`claude/nice-brahmagupta-dgs4vd` branch, December 2026.

## What it is

Bedrock Visuals is a **client-only Fabric mod** for **Minecraft Java 26.3**. It recreates Bedrock's
*Vibrant Visuals* look as a **deferred, physically based renderer**. It runs on Minecraft's own **Vulkan
backend** (renderpearl / Blaze3D on Vulkan). There is no OpenGL path: if the game starts on OpenGL, the
renderer's passes don't run.

It is a personal-use mod. It has **no public API** and no stable interface for other mods. Everything below
describes how it works internally, so another project knows what it can rely on and what to avoid.

### Pinned versions

The hooks target these exact builds (`gradle.properties`). The mod logs a warning at startup if a loaded
version differs.

| Component | Version |
| --- | --- |
| Minecraft | 26.3 |
| Fabric Loader / Fabric API | 0.20.1 / 0.165.0+26.3 |
| Sodium (**required**) | 0.9.2 |
| Distant Horizons (optional) | 3.3.4 |
| Flashback (optional) | 0.43.6 |
| Java | 25 |

Mod id: `bedrockvisuals`. Client entrypoint: `dev.bedrockvisuals.BedrockVisualsClient`.

### Where its look comes from

At startup it reads Bedrock's own data rather than hard-coding the look:

- **From a local Bedrock install** (`XboxGames\Minecraft for Windows\Content\data\resource_packs`): lighting,
  atmosphere, colour grading, fog, water, biome settings and the quality presets.
- **From Mojang's `bedrock-samples`** (`%USERPROFILE%\bedrock-samples\resource_pack`): each block's material
  maps (MERS: metalness, emissive, roughness, subsurface) and normal maps.

Block colours still come from Java's own textures. A Java-to-Bedrock texture-name map
(`texture_map.json`) links the two. Without the Bedrock data it falls back to defaults and looks
noticeably worse.

## How a frame is drawn

The renderer runs inside Minecraft's frame graph, just before Minecraft opens its main render pass
(`LevelRendererMixin` → `DeferredRenderer.beforeMainPass`). In order:

1. **Per-frame state.** Time of day, biome blend and the sun/moon (`LightingState`, from Bedrock's lighting
   files). Volumes around the camera are refreshed too: sky/block light, coloured block light, point lights,
   water columns and Distant Horizons heights.
2. **Shadow maps** (`ShadowPass`). Sodium's solid and cutout terrain is drawn again from the sun, or from the
   moon once the sun is below the horizon, into Bedrock's four cascades (about 21/43/64/128 blocks).
3. **G-buffer** (`GBufferPass`). Sodium's solid and cutout terrain is drawn into four targets plus depth:
   - **albedo:** texture × tint × vertex AO, unlit;
   - **normal:** world-space;
   - **material:** metalness, emissive, roughness, subsurface, from a material atlas laid out like Java's
     block atlas;
   - **light:** Minecraft's block and sky light levels.
4. **Reflection probe** (`SceneProbe`/`SkyProbe`). A cube map of the sky and the nearby terrain, recaptured
   now and then (Bedrock's schedule), used where screen-space reflections find nothing.
5. **Entity shadows**, then the optional **ray tracing** (needs hardware ray queries):
   - `RtShadows`: sun and moon shadows traced through every loaded chunk;
   - `RtEmissive`: light from glowing texels, bounce light and light carried by entities.
6. **Lighting pass** (`LightingPass`, shader `lighting/deferred.fsh`). One full-screen pass lights the
   G-buffer with:
   - the sun or moon (only one is the directional light at a time, as in Bedrock), shadowed;
   - sky fill and ground bounce, scaled by sky light;
   - block light in Bedrock's colour curve, and emissive;
   - GGX specular and probe reflections;
   - volumetric fog from a froxel grid (`FroxelVolume`).

   The **Bedrock sky** replaces Java's sky. Distant Horizons' terrain is composited and lit here too.
7. Its depth is copied over Minecraft's. **Entities** are drawn through a lit variant, then **water**:
   Minecraft's order-independent transparency stages, with water re-shaded and screen-space reflections
   (`WaterPass`, `ReflectionPass`). Particles and clouds get Bedrock-style lighting.
8. **Minecraft's main pass continues**, with the solid and cutout terrain removed (already drawn). Anything
   else drawn in it lands on top of the lit image.
9. **Post:** Bedrock's auto exposure (histogram, adapts over about a second), local exposure, bloom, colour
   grading and tone mapping.
10. **Temporal AA** (`TemporalAA`, Bedrock's TAAU) resolves after the level and **before the hand and HUD**.
    The hand and HUD are drawn normally on top.

If any pass throws, it logs the error and switches itself off for the session. The game keeps running and
falls back towards vanilla for that part. F8 toggles the deferred lighting; F7 cycles debug views.

## Offline (export) mode: important for anything driving the camera or recording

The renderer knows when a video export is running through **FREX's "flawless frames" convention**
(`compat/FlawlessFrames`). Any exporter that declares a `frex_flawless_frames` entrypoint and switches its
activator on during an export gets this treatment: Flashback does, and Replay Mod would too. While it's on
(`OfflineRender.active()`):

- **Each output frame is drawn several times.** Minecraft extracts the level **once**. The renderer then
  draws it N times (sub-frames, 8 by default, `exportSubframes` in settings), each with a sub-pixel jitter.
  The average replaces the frame before the hand and HUD. TAA is off.
  - **Integration consequence:** anything hooked into *level rendering* runs N times per output frame. Code
    that advances state per render call (animations, counters, random seeds, camera smoothing) must advance
    per game time or per output frame, not per draw. The camera must be the same for every sub-frame.
- **Every frame is complete.** Work that is spread over frames while playing (shadow cascades, the
  reflection probe, light volumes) is done in full each output frame.
- **The renderer's clock is the replay's** (`RenderClock`). Exposure adaptation, fades, water ripples and
  caustics advance by game time, so they move at the right speed whatever the export's frame rate.
- **Overscan** (`ExportOverscan`, with Flashback's export job). The frame is rendered larger, with a wider
  field of view (wrapped around `Camera.calculateFov`), and the video takes the centre. Screen-space
  effects can then see past the edges.
  - **Integration consequence:** a mod that sets its own FOV or projection should go through
    `Camera.calculateFov` so the overscan composes with it. A projection built separately won't match.
- **Ray tracing is meant for exports.** It's quality over speed: traced shadows and light are on in exports
  even when they're too slow for play.
- **Flashback player smoothing** (`ReplaySmoothing`, optional). Replays the player by ticks with normal
  interpolation, instead of Flashback's per-frame recorded positions.

Flashback is otherwise reached without mixins, except for three small ones: overscan size, overscan crop,
and player smoothing.

## Ways to control it from outside

There is no API, but there are three working control surfaces:

1. **Settings file**, `config\bedrockvisuals\settings.json`. Read at startup and also editable in Sodium's
   Video Settings, under the "Bedrock Visuals" page. Keys:
   - `temporalAntiAliasing` (bool)
   - `shadows`: `"maps"` | `"traced"`
   - `sunRadius` (degrees)
   - `light`: `"off"` | `"replace"` | `"floor"`
   - `lightGain`, `lightFloor`
   - `entityLights`
   - `bounce`, `bounceGain`, `skyBounce`
   - `exportTracedShadows`
   - `samples`, `exportSamples`, `exportSubframes`, `exportSkipSettled`

   The quality preset (Bedrock's: shadows, fog, reflections…) lives in `config\bedrockvisuals\quality.json`.
2. **`/bv` client commands**, e.g.:
   - `/bv quality <tier> <performance|quality>`: picks a Bedrock preset (`/bv quality` lists them)
   - `/bv shadows traced|maps|radius <deg>|compare`
   - `/bv light replace|floor|off|gain|samples`
   - `/bv bounce on|off|gain`
   - `/bv offline on|off|samples <n>`: force the export preset without an export
   - `/bv status`: diagnostics to the clipboard
   - `/bv capture`, `/bv scene`
3. **Dev script runner** (dev client only, `gradlew.bat runClient -PbvScript=<file>`). It plays a text
   file line by line:
   - `replay <zip>` and `export <folder> <startTick> <endTick> <w> <h> [fps]`, which drive Flashback;
   - `view <debug view>`, `lighting on|off`, `taa on|off`, `exposure lock|unlock`, `smoothplayer on|off`;
   - `wait <s>`, `quit`, and any `/command`.

   This is how automated test renders are made today.

Calling the renderer's `public static` Java methods directly from another mod is possible, but those
methods are internals and change without notice.

## What to watch for when integrating

- **Vulkan + Sodium are required.** The terrain hooks are Sodium internals (mixins on its chunk renderer,
  section manager and viewport), pinned to 0.9.2. Iris or other shader mods that replace the terrain pipeline
  will conflict.
- **Custom world geometry** drawn in Minecraft's main pass (custom block renderers, overlays, debug lines)
  is drawn *after* lighting, on top of the lit image, unlit by Bedrock's lighting. It doesn't cast
  renderer shadows and isn't in reflections. Normal entities and block entities go through the renderer's
  lit entity path, and so does anything drawn with Minecraft's entity render types (shader `core/entity`).
  Planned, once it shows up as a real visual problem: a way for custom geometry to draw into the G-buffer,
  so it's lit and shadowed exactly like terrain. If your geometry looks flat or unlit, report it.
- **Post effects** of your own should run after the level is drawn. In exports, anything before the
  "after level, before hand" point is averaged over sub-frames; anything after is drawn once over the
  average.
- **Camera control** should go through Minecraft's `Camera` (position, rotation, `calculateFov`). The
  renderer reads the main camera each sub-frame and rebuilds TAA motion from camera movement and depth.
  There are no per-pixel motion vectors. A camera move of more than 24 blocks between frames counts as a
  teleport and resets TAA's history (and snaps the biome and settings blends). A smaller hard cut is treated
  as motion, so it can smear for a frame or two while playing (not in exports, where TAA is off).
- **Time of day and weather** come from the client level and drive all lighting. Jumping time is handled
  (the probe redraws at once). Exposure eases over about a second while playing.
- **Distant Horizons** is used through its public API only, through the `lod/DistantTerrainSource`
  interface (DH is the only implementation today). Turn DH's own TAA off for exports.
- **Debugging:** `run\logs\latest.log` has one-line `[gbuffer]`, `[lighting]`, `[shadows]`, `[water]`,
  `[raytrace]`, `[script]` messages when each pass first runs or fails. `/bv status` gives a full report.

## Further reading in the repository

- `README.md`: build, layout, each rendering step in more detail.
- `TESTING.md`: test world, F9 contact sheets, reference shots.
- `docs/bedrock-renderer-notes.md`: what Bedrock's renderer actually does (from its shaders and GPU
  captures), the source for most decisions.
- `docs/ray-tracing-notes.md`: the ray-traced shadows and light.
