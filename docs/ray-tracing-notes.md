# Ray tracing for offline exports: notes

Notes for the offline preset's ray tracing (design doc, "Offline-only extras": ray-traced shadows and
reflections). They draw on NVIDIA's RTX Remix for Minecraft
([NVIDIAGameWorks/rtx-remix-minecraft](https://github.com/NVIDIAGameWorks/rtx-remix-minecraft), Apache-2.0,
read on 2026-11-18).

## What RTX Remix for Minecraft is

- **The mod:** a Fabric/Forge/NeoForge mod for Minecraft 1.21.1, which renders through OpenGL. It captures the
  scene and submits it to NVIDIA's RTX Remix runtime (dxvk-remix, `d3d9.dll`) through the Remix C API (0.16),
  over a JNI bridge (`rtxremix-java/`).
- **The scene it submits:** meshes, materials, instances, lights and a camera. Particles, sky and clouds are
  submitted too.
- **The renderer:** the runtime is a complete path tracer, with ReSTIR-style light sampling, a neural radiance
  cache (NRC/SHaRC), its own volumetrics, denoising, DLSS, auto exposure and ACES tone mapping. The mod only
  feeds it a scene and does none of the lighting itself.
- **Output:** the runtime presents into the game's window, or into an interop image (below).
- **Requirements:** RTX 30-series or newer and NVIDIA driver 616.92+. The runtime ships separately, with
  telemetry and crash reports on by default.

## What could carry over

**Host integration (`HostGraphicsIntegration`, `remix_c.h`).** With `StartupInfo.interopImage`, Remix renders
into an image it exports:
- the image's memory as a Win32 handle (`imageMemory_Handle`), plus a read-only primary depth image;
- two timeline semaphores, `dxvkDoneSemaphore` and `clientDoneSemaphore`.

The game imports the image and waits for `dxvkDone`. It draws its post effects and UI on top, then signals
`clientDone`. Remix then presents, so the game's own swapchain present must go.

The mod does this in OpenGL (`glImportMemoryWin32HandleEXT`, `glWaitSemaphoreEXT`). A Vulkan host would do
the same with `VK_KHR_external_memory_win32` and `VK_KHR_external_semaphore_win32`. Minecraft 26.3's
`com.mojang.renderpearl.backend.vulkan.VulkanDevice` exposes `vkDevice()` (LWJGL) and `vma()`, so the mod
could make those calls. `dxvk_CopyRenderingOutput` also hands out the depth, normals and picking buffers.

**Scene capture, as they found it has to work for a path tracer:**
- **Terrain:** section meshes come from Minecraft's own builders and are merged into chunk-column assets, split
  into byte-capped pages. The render thread publishes them under a frame budget and retires replaced pages
  through a bounded queue.
  - Static terrain gets its own BLAS, built once (`rtx.minimizeBlasMerging`). Merged BLASes were rebuilt every
    frame.
  - Chunk delivery and unloads are paced by measured render-thread cost.
- **Entities:** captured in place from vanilla's own submissions, so each model is evaluated once. They are
  captured on the render thread only, because vanilla shares mutable model parts.
  - Entities outside the frustum are swept up, closest first under a budget, because a path tracer needs
    them for shadows and reflections.
  - Coplanar decals (banner layers) go in as one mesh in paint order.
- **First person:** the hand and held items use a separate view-model camera, so they don't shadow or reflect
  in the world.
- **Particles:** prepared on a worker and published one frame late.
- **Lights:** block lights come from resource-pack rules keyed by block state, as sphere lights. They're
  submitted per frame, so culling a light is simply not drawing it, and they're culled by a power-aware reach
  with hysteresis.
  - A camera-locked light gets volumetric radiance scale 0. The volumetric grid reuses last frame's
    radiance, so a moving emitter would smear.
- **Sun and moon:** distant lights with angular diameters, their radiance dimmed by an air-mass
  transmittance.
- **Materials:** LabPBR is converted:
  - roughness = (1 − smoothness)²;
  - metallic = f0 ≥ 230;
  - AO from the normal map's blue channel multiplied into the albedo;
  - emission from the specular map's alpha, with vanilla block luminance not counted as emission.
- **Scale:** Minecraft's units are metres, and Remix's volumetrics assume centimetre-scale D3D9 games, so they
  set `rtx.sceneScale` to 0.01.
- **Timing:** their camera paths have a `fixed-60` clock (one 60 Hz step per rendered frame) for
  deterministic replays, like RenderClock's export clock.

## What it means for this renderer

**Using Remix itself for exports** (submit our scene, take its interop image) would get a full path tracer
quickly, but it is a different renderer:
- Remix lights, fogs, exposes and tone maps the scene its own way, not Bedrock's. That is the opposite of
  "fidelity to Bedrock first".
- It needs its own runtime and NVIDIA-only hardware.
- It would mean a second Vulkan device beside Minecraft's, and a Vulkan port of their OpenGL interop.
- Their mod targets 1.21.1 (OpenGL), not 26.3, so its capture code can't be used as it is.

**Our own ray tracing inside the deferred pipeline** keeps Bedrock's look, which is what the design doc
calls for: ray-traced shadows and reflections only, everything else as now. Using Vulkan's ray-query
extensions (`VK_KHR_acceleration_structure`, `VK_KHR_ray_query`) from the lighting and reflection passes, it
would need:
- **The extensions enabled at device creation.** renderpearl picks its device features
  (`backend/vulkan/init/FeatureSet`) when it creates the device, so this means a mixin there.
- **BLASes from Sodium's section meshes.** One per section, built when Sodium uploads a section and kept
  until it changes, as Remix's lesson says. Plus a TLAS each frame, with entities captured from Minecraft's
  submissions (we already intercept them) and swept outside the frustum.
- **Distant Horizons' terrain** as coarse BLASes, or left to the screen-space and height-map paths it has
  now.
- **Where the rays replace the screen-space paths:**
  - reflections where SSR misses, in place of the probe;
  - sun shadows past the cascades, in place of the height-map march;
  - point-light shadows.
- **Accumulation:** the offline preset's sub-frames already average jittered samples, so the rays can take
  one sample a sub-frame without a denoiser.

Their capture lessons carry over to either path: section BLASes built once, render-thread-only object
lifetimes under frame budgets, off-frustum entities for shadows and reflections, and the view-model split.

## Progress

**Phase 1, ray queries on Minecraft's device (done, 2026-11-18).**
- `mixin/renderpearl/VulkanFeatureSetsMixin` adds an optional feature set, which renderpearl enables at device
  creation where the GPU has it:
  - extensions `VK_KHR_acceleration_structure`, `VK_KHR_ray_query` and `VK_KHR_deferred_host_operations`;
  - features `accelerationStructure`, `rayQuery` and the 1.2 `bufferDeviceAddress`.
- `raytrace/RayQuery` reports whether the device came up with it. `RayQuerySmokeTest` proves it once a world
  is loaded:
  - it builds a one-triangle bottom level and a top level, all in raw Vulkan through LWJGL;
  - it casts four rays from a compute shader compiled with the game's shaderc (GLSL `GL_EXT_ray_query`);
  - it reads the results back. On the RTX 3080 Ti: hits [1, 0, 0, 1] at t = 1, about 0.3 s, once.
- The status report has a `ray queries` line, and ScriptRunner's `raytest` line runs the test again.
  A `ray-traced scene` line follows it.

**Pitfalls met:**
- renderpearl's VMA isn't created with buffer device addresses, so the ray tracing allocates its own memory
  (`VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT`).
- These LWJGL setters don't fill in their counts:
  - `VkWriteDescriptorSet.pBufferInfo` leaves `descriptorCount`, and the buffer is then silently unbound;
  - `VkWriteDescriptorSetAccelerationStructureKHR.pAccelerationStructures` leaves
    `accelerationStructureCount`;
  - `VkAccelerationStructureBuildGeometryInfoKHR.pGeometries` leaves `geometryCount`.

  Set them explicitly. Without the Vulkan SDK's validation layers, the only symptom was a dispatch that wrote
  nothing.

**Phase 2, the world as ray queries see it (done, 2026-11-18).** `raytrace/RtScene`, off unless turned on
(`rtscene on`, or `rtview`), rebuilt after every render of the level, before the hand:
- **Memory and submissions (`RtDevice`).** The ray tracing has its own VMA allocator on Minecraft's device,
  made with buffer device addresses. Its command buffers go to the game's graphics queue on the render thread,
  each with a fence. Freed memory waits for the next submission to finish.
- **Terrain (`SectionGeometry`).** One bottom-level structure per Sodium section, built once and kept until
  the section changes or unloads:
  - `RenderSectionManagerMixin` copies each pass's vertices out of Sodium's build output before Sodium
    uploads and frees them, and drops sections Sodium unloads.
  - Up to three geometries per section: solid (opaque), cutout and translucent (non-opaque, so shaders can
    alpha-test them later). Each quad is two triangles, (0, 1, 2) and (2, 3, 0), in Sodium's order.
  - Positions are decoded on the CPU into a staging buffer that the build reads and then drops. Sodium's own
    vertices (`CompactChunkVertex`, 20 bytes) are copied to the GPU and kept, for shaders to read a hit's
    texture coordinates, colour and light.
  - At most 96 sections or 2^20 vertices are built a frame, oldest first.
- **Entities (`EntityGeometry`).** Captured from Minecraft's own staged draws between the start of the level
  and the hand, so the hand stays out:
  - draws for the entity shader in the `ENTITY` format, as quads (entities, block entities, items in the
    world), not the blob shadows, glints or emissive layers;
  - their positions are camera-relative, and they are rebuilt into one structure each frame;
  - `EntityRendererMixin` keeps entities within 48 blocks drawn even out of view while the scene is on.
- **Top level.** Instances are placed relative to the camera's block. Each instance's custom index points into
  a table of its vertices' address, kind, stride and its geometries' first vertices and passes.
- **Checked on the RTX 3080 Ti:**
  - `rtview <file>` saves a picture of the scene, traced from the camera and lit by the sun with ray-traced
    shadows. Against the game's own frame, the terrain lines up, and the pig, cow and boat land on the same
    pixels.
  - Sections unload after a 1,500-block teleport (about 900 kept at render distance 8, 115 to 170 MB).
  - The scene costs 0.5 ms of CPU a frame standing still and 0.8 ms flying at 20 blocks a second; frame time
    is unchanged within noise (4.8 ms either way).

**Pitfall met:** LWJGL's `memAddress(buffer)` already includes the buffer's position. Adding the position again
wrote past a buffer and crashed the JVM (an access violation in `jbyte_disjoint_arraycopy`).

**Still to do for the scene:**
- compact the section structures (about half the memory);
- alpha-test cutout geometry against the block atlas in the shaders;
- include particles;
- add Distant Horizons' terrain past the render distance.

**Phase 3, ray-traced sun and moon shadows (done, 2026-11-18).** `raytrace/RtShadows`, chosen with
`/bv shadows maps|traced|compare` (script: `rtshadows off|on|compare`):
- **Where it runs.** renderpearl records a whole frame into its command buffers and submits it once at the end.
  So the trace is recorded into that frame: `VulkanCommandEncoder.execute` takes a command buffer of ours,
  between the G-buffer and the lighting pass.
  - renderpearl keeps every image in the general layout and puts full memory barriers between its passes, so
    the compute shader samples the G-buffer's depth and normals directly.
  - renderpearl textures can't be storage images (no storage usage). The result is written to a buffer and
    copied into a renderpearl texture, `RtShadowMap`.
  - The scene is built just before the trace, once each render of the level. Minecraft has prepared the
    level's entities by then, so the shadows use this frame's entities.
- **Freeing memory.** Our resources are now also used inside renderpearl's submissions. Freed memory, and each
  trace's command buffer, descriptor set and output, therefore wait for renderpearl's timeline semaphore to
  pass the submission that was being recorded (`VulkanCommandEncoderAccessor`). The offline preset traces
  eight times in one renderpearl submission, each trace with its own resources.
- **The test.** It matches the lighting pass's own shadow test:
  - the pixel's world position comes from the same inverse view-projection;
  - axis-aligned faces are snapped to their 1/16 texel's centre;
  - crossed plants (no axis-aligned normal) are turned towards the light, and their rays ignore hits in their
    own block, where the plant's other quad stands;
  - solid and cutout terrain cast shadows, with cutout alpha-tested against the block atlas using Sodium's own
    cutoff (the material bits of the hit quad's vertex);
  - translucent terrain casts no shadow, as in the maps;
  - entities cast shadows;
  - each ray aims at a random point of the light's disc (0.27 degrees by default), new each frame and pixel.
- **In the lighting pass** (`deferred.fsh`), the traced visibility replaces the cascades' test and their edge
  fade, for Java terrain only. The sky-light guards against cave light leaks still apply. So does the far
  terrain's height-map shadow past the loaded chunks.
- **Checked on the RTX 3080 Ti, test scene, morning sun:**
  - On surfaces the light really reaches (N·L at least 0.1), the comparison view's two verdicts, guards
    included, disagree on 4.1% of pixels: single grass-blade pixels and the edges of tree shadows.
  - Lower N·L was compared too, and the disagreements there had the same final brightness either way, since
    such faces get almost no light.
  - The traced frame and the shadow-map frame differ by more than 10 grey levels on 4.7% of pixels.
  - Cost: 0.12 ms of GPU a frame at 854x480 (3.72 against 3.59 ms average).
  - Eight sub-frames a frame (the offline preset) with a 1.5-degree light ran cleanly.

**Pitfall met:** `reload` (resource packs) reads shaders from `build/resources/main`, not from `src`. After
editing a shader, run `gradlew.bat processResources` before reloading, or the change is silently missing.

**Still to do for the shadows:**
- the hand and the item in it, which the scene leaves out, cast no ray-traced shadow;
- Distant Horizons' terrain is still shaded by its height-map march, not by rays;
- the offline preset doesn't switch the traced shadows on by itself yet.

**Phase 4, emissive texels as lights (done, 2026-11-18).** `raytrace/EmissiveLights` and `RtEmissive`, chosen
with `/bv light off|replace|floor` (script: `rtemissive`, `rtgain`, `rtfloor`, `rtsamples`, `rtexportsamples`;
`rtlights <file>` dumps the lights):
- **The lights.** When a section's structure is built, each quad whose texels have emissive in Bedrock's
  material maps becomes an area light, a parallelogram in position and texture coordinates. The material atlas
  now keeps its level-0 emissive channel on the CPU for this.
  - A block that gives off Java light but barely glows in Bedrock's maps (mean emissive under 0.1: lava,
    glowstone, shroomlight) glows by its light level / 15 instead. The block is found just behind the quad,
    and only in sections whose palette has a light-giving block.
  - Fluids draw their surfaces from both sides; those duplicates are dropped.
- **The grid.** Around the camera, 24 x 12 x 24 cells of 4 blocks list the 48 lights that light each cell
  most (power over squared distance to its nearest point). Each light reaches as far as its power allows
  (estimated irradiance 0.004, at most 32 blocks). The grid is world-aligned and rebuilt only when the camera
  changes cell or the lights change; that takes 2 to 10 ms of CPU near the test scene's 263 lights.
  - Each cell keeps its lights' centres and powers next to each other. Weighing them per pixel used to read
    whole light records, which cost about 3 ms; now it's about 0.5 ms.
  - At first a cell kept only 24 lights. That was too few for a 3x3 lava pool drawn from both sides: cells
    dropped some of its faces, and their borders showed as sharp-edged dark rectangles.
- **The trace.** For each pixel, at its texel's centre:
  - one of its cell's lights is picked in proportion to its unshadowed estimate;
  - a uniform point of that light is chosen;
  - the texel's glow there is the block atlas colour times the emissive times 2, as the lighting pass draws
    emissive surfaces;
  - a shadow ray goes to it (cutout alpha-tested, translucent passing light);
  - the light that arrives over pi goes to an RGBA16F texture.
  - On a stand-in light's own surface (lava), alpha is 1, and the lighting keeps Bedrock's block light there:
    lava's look came from block light, not from its texels.
- **In the lighting pass:** `replace` puts the traced light in place of Bedrock's block light term. `floor`
  takes the larger of the traced light and 0.35 of Bedrock's block light.
- **Calibration** (test scene at night, exposure locked with the new `exposure lock` script line, 8 samples):
  - gain 12 matched Bedrock's brightness a block from glowstone, and 10 is the default;
  - big glowing faces (sea lantern, shroomlight) come out brighter than Bedrock's block light;
  - small ones (a torch) come out dimmer, since the light falls off as distance squared, not Minecraft's
    linear levels.
- **Samples:** 1 a frame while playing (noisy; TAA averages it), 4 a sub-frame in exports (32 over the 8
  sub-frames; some grain remains).

**The texel cache (2026-11-18): the grain fixed.** At first every pixel traced its own random light and point
and kept only its own samples: 1 a frame while playing, 32 over an export's sub-frames. That left visible
grain. Now the light is cached per 1/16-block texel of the world, which was the design's per-texel lighting
from the start (`raytrace/TexelCache`):
- **Accumulate.** Every pixel adds its samples to its texel's entry, so a texel gathers its pixels' samples
  across frames instead of each pixel keeping its own. The entries live in a GPU hash table of 2^21 entries,
  48 bytes each, about 100 MB. Samples are summed as 1/1024 fixed point with atomic adds.
- **Blend.** A pass over the entries blends each frame's samples into a running history (see the fixes below
  for how it is weighted and how it follows changes). Entries unseen for 600 frames are freed.
- **Gather.** Each pixel reads its texel's history.
- **Keys.** A texel is its world texel coordinates and its face's direction. A crossed plant is its 1/16
  cell, since it has no axis-aligned face. Only the G-buffer's terrain is cached, so texels never move.
- **Result.** The test room comes out smooth while playing (after a few seconds), while flying through it,
  and in exports.

**Pitfall met:** GLSL's `%` is also Java's format marker. `String.formatted` on shader source threw at class
load and crashed the game, so shader constants go in with `replace`.

**Still to do for the emissive light:**
- emissive entities and items, and moving lights (entity light sources);
- the forward-lit entities, water and volumetric fog still use Bedrock's block light;
- glossy reflection of the lights;
- in exports the grid is rebuilt every frame the camera changes cell (up to about 10 ms of CPU near many
  lava faces).

**Phase 5, bounce light (done, 2026-11-19).** `/bv bounce on|off`, `/bv bounce gain <x>` (script: `rtbounce`,
`rtbouncegain`), in the same pass as the emitted light (`RtEmissive`, now three stages over `TexelCache`):
- **The sample.** Each texel sample also casts a cosine-weighted ray. Where it meets terrain or an entity, the
  surface sends back:
  - the sun or moon on it: albedo / pi x light x N.L, with its own shadow ray, the lighting pass's direct
    diffuse;
  - plus albedo x the light cached at its own texel, emitted and bounced.

  With a cosine-weighted pdf that radiance is the sample itself, in the cache's units. Because the cache feeds
  itself, more bounces build up over the frames.
- **Surface colours.** Terrain takes the block atlas colour (linearised) times Sodium's vertex colour (biome
  tint and ambient occlusion). Entities take their vertex colour x 0.4, since their textures aren't in the
  block atlas. Translucent terrain lets rays through.
- **What's left out.** Sky light isn't bounced (a miss adds nothing), since Bedrock's sky ambient term stays and
  would be counted twice. Rays hitting emissive texels don't add their glow, which the direct sampling already
  counts.
- **The cache.** Entries are now 80 bytes, with two channels: emitted (A) and bounced (B). In the lighting
  pass, A replaces the block light (or sits over its floor), while B adds to the indirect light after
  Bedrock's max(block + sky, ambient). The output texture is twice the G-buffer's width: A on the left half,
  B on the right.
- **Distance levels.** Texels coarsen with distance from the camera: 1/16 block within 32 blocks, then 1/8,
  1/4, 1/2 and 1 block out from 256. Far texels are smaller than a pixel anyway, so they now gather samples
  faster and fill less of the table.
- **Checked on the test platform, morning sun, exposure locked:**
  - the underside of the platform, seen from below, came out 3.9x brighter, lit warm by the savanna below;
  - in the roofed room, the ceiling over the sunlit strip of floor came out 24% brighter, the middle of the
    ceiling 16%, and the walls 3-9%;
  - the normal frame and the export agree (both converged);
  - at night with the emitted light on, bounce added 7% over the whole frame;
  - cost: about 1 ms of GPU at 854x480 with shadows, emitted light and bounce all on.

**Texel static fixed (2026-11-19).** The cached light flickered texel by texel, like TV static. In a still
night scene with TAA off, 13.5% of pixels changed by more than 8 levels between frames 0.3 s apart (0% without
ray tracing). Three causes and fixes:
- **History blend.** The history weighed each frame by its sample count. A texel near the camera spans many
  pixels and so gets many samples a frame, and each frame outweighed the history (about 60% new): near texels
  were re-rolled every frame. Now each frame's mean counts as one frame (weight 1 / (frames held + 1)), with
  96 frames held while playing (about 1.5 s) and 256 sub-frames in exports. 13.5% fell to 4.0%.
- **Bright samples.** A sample is capped at 64 (was 2048), so a rare bright one (a light picked with a small
  probability, seen close) can't flash a texel. A little light right by the brightest lights is lost.
- **Even sampling.** The light pick, the point on the light and the bounce direction come from the R3
  low-discrepancy sequence over frames, offset per pixel (a Cranley-Patterson rotation), instead of
  independent random numbers. Each pixel's samples spread evenly over the frames.

Result: 0.4% with TAA off (mean change 1.15 levels against 0.12 without ray tracing), and 0.0% with TAA on.
A glowstone placed in the room lights it within half a second.

**Slow light changes fixed (2026-11-19).** The long average that stopped the static made changes crawl: a
sea lantern placed in the room took about 3 s to light its surroundings, and a removed one was still half there
after 1.2 s. Three changes:
- **A fast average beside the slow one.** Each texel also keeps a 6-frame average, and the frames' variance.
  When the fast average is further from the slow one than its noise explains (4 standard deviations, and a
  twentieth of the light), the slow one jumps to it. Entries are now 112 bytes.
  - Testing single frames against the history instead brought the static back (11%): single frames are too
    noisy.
- **React to world changes.** When a built section is rebuilt (a block placed or broken), every texel's slow
  average is held to 8 frames for 0.6 s while playing, or 16 sub-frames in exports. The changed light and its
  bounce settle within that window, and the average then grows back a frame at a time.
  - A 10-frame window was too short at a high frame rate, and 0.3 s left the bounce behind, since the bounce
    reads light that is itself still settling.
- **History in time.** While playing, the slow average reaches back about a second (16 to 96 frames), not a
  fixed 96 frames. In exports it covers 64 sub-frames (8 output frames), down from 256.

Results, still night room:
- around the placed lantern, 93% of its light shows after 0.3 s and 98% after 0.6 s (it took about 3 s);
- a removed light is 67% to 95% gone after 0.3 s across runs (it was 23%);
- the static stays fixed: 0.3% of pixels change by more than 8 levels with TAA off.

Bedrock's own path settles at a similar pace without ray tracing (89% of the frame's change after 1.2 s): its
fog's light volume refreshes a few slices at a time.

**Near-instant light changes (2026-11-19).** A change now shows in the frame Minecraft draws it in:
- **Wipes.** Each cache entry keeps its world block and level (entries are now 128 bytes). When a built section
  is rebuilt with other geometry, every cached texel within 24 blocks of it, on screen or not, has its history
  wiped for two frames, and its first frames take extra samples (12, then 6, 4, 3 and 2) so they aren't
  static. For 24 frames after a wipe a texel's average holds at most 8 frames, then the long one resumes.
  - A section's mesh is hashed without its light levels, so rebuilds that only carry Minecraft's light engine
    spreading a change don't wipe: the rays don't see those.
  - The global 0.6 s quick-blend window is gone.
- **Bounce feeding.** Bounce rays read the fast average of the texels they hit, not the slow one shown. Light
  passed on surface to surface took a second more to settle for every bounce.
- **Light volume.** Within 0.3 s of a block edit, every slice of Bedrock's fog light volume is checked each
  frame, not only the usual 3 of 48; only chunks that changed are read again.
  - Chunks loading as the camera moves don't count as edits: counting them cost up to 3.4 ms a frame while
    flying, and now it's 0.9 ms (p99) as before.
  - The coloured block light is spread again at once after an edit, instead of at most once a second.
- **Test tool fix.** `exposure lock` now freezes local exposure's adapted level too. It kept adapting
  before, which showed up as a slow tail in every measurement.

Results:
- the traced light shows in the same frame as the placed lantern's own block;
- the log puts the cache wipe 5-17 ms after Sodium's rebuild;
- a `/setblock` takes 24-110 ms from the command to Sodium's rebuild, through the built-in server;
- Bedrock's own path settles fully by 0.2 s (it was 1-3 s with the old lock);
- in the second after a change the frame rises by a level or two out of 255 as the extra noise averages out
  (noise darkens an average through the tone map). It goes up or down between runs, with or without bounce.
- the still-scene flicker stays at about 0.5% of pixels changing by more than 8 levels with TAA off.

**Phase 6: light from moving entities, and a settings page (2026-11-19).**
- **Entity lights** (`EntityLights`). Each frame, up to 32 entities near the camera that give off light, by
  rule as LambDynamicLights does: held or dropped glowing blocks (their Java light level), lava buckets,
  burning entities, blazes, magma cubes, glow squids, allays, fireballs, spectral arrows, experience orbs.
  Each is a small sphere, coloured by the packs' light colour for the block where there is one. A held light
  sits at the hand (in first person, where the first-person hand is), pulled back out of any block between
  the eye and it.
- **Ratio estimator.** A moving light can't go through the texel cache's averages: it would smear. Its
  unshadowed light is computed analytically per texel every frame (GATHER), and only its visibility is
  sampled (TRACE: one light picked by its unshadowed contribution, a point on its sphere, a shadow ray through
  the terrain all the way and through entities short of the last 0.7 block, so the carrier's own hand doesn't
  block it). The texel keeps the share of those rays that reached it, averaged with weight 0.5 a frame. Light
  follows the carrier at once; shadows lag a frame or two.
- **Entity shadows over static light.** Entities moving through the slow average A left trails of shadow
  for up to a second. Now A and the bounce B trace the terrain only, and entities' occlusion of the emitted
  light is a separate share (weight 0.3 a frame) subtracted when shown. Both entity terms are averaged
  with the texel's four neighbours on its face when shown, which took the speckle out of entity shadows.
- Cache entries grew to 160 bytes (`sumC`, `fastC`): 335 MB for 2^21 entries.
- **Calibration.** A dropped torch adds the same light around it as the torch placed there (+0.0174 linear
  luminance in both, `EntityLights.INTENSITY` 0.08). No measurable frame cost at 854x480 (8.40 ms with,
  8.37 ms without).
- **Settings** (`config/Settings`, `compat/SodiumOptions`): Sodium 0.9's config API
  (`sodium:config_api_user`), three pages; saved to `settings.json` and applied at startup. The scene can now
  be switched on before the Vulkan device exists (it waits for it). With every ray-traced feature off, the
  scene is freed.
- Script lines: `rtentities on|off`, `settings <page>` / `settings close`.

**Dark speckle on arriving somewhere (2026-11-19).** Arriving in an area at 1080p, most texels stayed dark for
many seconds and lit up one by one. Two causes:
- **Chunk loads counted as edits.** Sodium rebuilds a section when the chunks around it load (its border
  faces change), and the cache wiped every texel within 24 blocks for each rebuild that changed a section's
  shape. Arriving, that is every frame for seconds: texels never got past their first few samples, which
  for a texel lit by many lights are mostly zero. Wipes now need a block placed or broken in or beside the
  chunk within 1.5 s (`ChunkChanges.editedNear`); unloads don't wipe either.
- **A full table.** Entries were only freed after 600 frames unseen, so after travelling at 1080p new texels
  could find no free slot among their 8 probes. A new texel now takes over the probed entry unseen longest,
  if unseen for more than 30 frames (120 still left 2% of the room without light for half a second).
- Sections waiting for their ray-tracing structures, when more wait than a frame builds (96), are built nearest
  the camera first.
- **Coarser texels stand in** (the player's idea). Flying in, surfaces keep crossing to finer texel levels
  (32, 64, 128 blocks...), each new texel starting without light. Until a texel holds 8 frames of its own, it
  shows the nearest coarser texel over the same spot that has light (or, with none, the next finer one),
  fading to its own. Edits wipe the coarser texels near them too, so the old light can't show through.
- After a teleport at 1080p the room is fully lit in the first frame Minecraft draws it whole (0.9 s; the
  chunks take 0.8-0.9 s to show with ray tracing off too).
- At 1080p (`-PwindowSize=1920x1080`), flying 1,200 blocks out and back: before, the room was still speckled
  8 s after returning; after, nearly clean at 1 s and clean by 8 s.
- Also fixed: with ray tracing saved on, the game crashed at startup (the device was asked for before it
  existed).

**Still to do for entities:** entity textures' own emissive texels (eyes) aren't lights; the carried light
doesn't bounce; carried light on entities is unshadowed.

**Still to do for the bounce:** sky light bounced as well, in place of Bedrock's ambient term, as an option;
entity textures for their bounce colour; glossy (specular) bounce.

**Lava, and carried light colours (2026-11-19).**
- Lava barely glows in Bedrock's maps; its faces keep Bedrock's block light (the stand-in). The trace's test for
  them only knew each cell's 48 strongest lights, which a lavafall or a pool outnumbers, so most lava faces
  were lit like stone: dark. The lighting pass now also counts any face with weak emissive and more block
  light in the block behind than in front (the light volume) as one, and gives it Bedrock's light alone:
  adding the traced light from the next lava faces, hundredths of a block away, burnt it to flat red.
- Then lava still only looked lit, not glowing. Now blocks that give off Java light while their textures barely
  glow in Bedrock's maps on average (lava; EmitterColors.glowsAllOver) are flagged per block in the light
  volume (blue 64, or 192 when also solid), and with the traced light on, every face of a flagged block glows
  at its light level / 15, as the traced light takes its texels to: emissive, with its reflection scaled down
  as much (the slopes mirrored the glowing lavafall as pale patches). Per block; per-face tests against the
  light levels missed flowing lava's slopes.
- That flag's test, a mean glow under 0.1 over the block's textures, took in nearly every light: a torch's flame
  or glowstone's flecks are a small share of their texels, so torches, lanterns, glowstone, froglights, copper
  bulbs and lit furnaces glowed all over at their light level, sticks and frames included (`/bv light emitters`
  logs each light-giving state's glow: torch 0.6 texels at full glow, glowstone 25 of 256, lava 0). It is now
  liquids only, giving off light with no glowing texels (under half a texel's worth): lava. Solid blocks
  without glowing texels (enchanting tables, candles, amethyst, lit redstone ore) don't look lit up in Java or
  Bedrock either. The traced light's own stand-in test per quad (above) is unchanged: the gain is tuned to it.
- A carried glowing block's light colour is the mean of its model's texels weighed by their emissive in
  Bedrock's maps (EmitterColors): torch 1.0 0.74 0.33, lantern 1.0 0.53 0.15, soul torch 0.38 0.97 1.0.
  Blocks that barely glow (lava) weigh all their texels alike.

**Hard lines between lights (2026-11-19).** Each 4-block cell listed the 48 lights that matter most at it; a lava
pool and its lavafall (every lava face a light) crowded a sea lantern out of cells 3 blocks from it, and its light
stopped at the cell's edge in a straight line. Cells now list 96, and each 8 x 8 tile of pixels looks its cell up
up to half a cell away, at random every frame, so a light dropped from one cell's list fades out over a few
blocks. The pick among a cell's lights is a binary search over running totals. At 1080p, 1 ray a pixel: 16.8 ms
a frame before, 17.6 after; at 8 rays a pixel 33 before, 40 after.

**Entities lit by the traced light (2026-11-19).** Entities are lit forward (entity/entity.fsh), off the
G-buffer and the texel cache, and kept Bedrock's block light while the world around them had the traced light.
- **Probes** (`EntityProbes`): one a block in a 48 x 24 x 48 grid around the camera, each frame 8 samples of the
  emitted light from the light grid (shadow rays through the scene), kept as an ambient cube (the light on a
  surface facing each axis), averaged over up to 24 frames and reset where the world changes. Stored after the
  texel cache's entries in its buffer, wrapped by world position; output as an atlas the entity shader reads.
- Probes in solid blocks (the light volume's flag) are left out of the blend, so a mob standing on a floor isn't
  darkened by the probe inside it.
- The entity shader blends the eight probes around each point (ambient cube by its normal), adds the lights
  entities carry (unshadowed), and uses that in place of Bedrock's block light (or over the floor share).
- At 1080p, 1 ray a pixel: 17.1 ms a frame (17.6 before, within noise).

**Export check (2026-11-19).** The offline preset forced on (8 sub-frames, 16 rays a pixel each) in the test room with
mobs, at 1080p: 48 ms a frame on average, so about 3 minutes of exporting a minute of 60 fps video; 0.10% of pixels
change by more than 8 levels between frames a moment apart, against 1.38% while playing at 1 ray. A real Flashback
export is still to try.

**Performance at 1080p (2026-11-19).** The in-frame compute passes now time each stage on the GPU (logged every
10 s, FrameCompute). With everything on, in the test room at 1 ray a pixel: the traced light's TRACE stage 2.7 ms,
BLEND 0.14, GATHER 0.12; entity probes 0.25; traced shadows 0.12. The whole frame was 11.7 ms with ray tracing
off and 17.8 with all of it.
- GATHER no longer searches the cell's lights for lava (the light volume flag does it) and smooths entity terms
  only where an entity left a mark: about 1 ms.
- TRACE: pixels of texels many pixels wide trace with the chance that gives the texel about 16 samples a frame
  (TEXEL_SAMPLES; 4 or 1 brought back flicker: 0.12% and 0.99% of pixels against 0.04%); half the samples
  trace the bounce, counted twice (2.7 to 2.26 ms, no more flicker). Exports keep every sample.
- Tried and left: 64-block bounce rays (0.2 ms, loses far sunlit terrain's bounce); writing texel positions
  only when they change (no difference, kept).

- **Coloured light through stained glass.** Translucent terrain used to let rays through untouched. Now every ray that tests for shadow multiplies in each translucent face it crosses (RtShadows.TRANSLUCENT_TINT): the sun and moon shadows (RtShadowMap's rgb, the lighting pass tinting the light that casts by it), the light from emissive texels, the bounce's sun rays and the entities' probes. A face lets through its texel's hue (brightest channel at 1; dark glass dims) by the square root of its alpha, under another square root since a block or pane has two faces. Plain colour and alpha read too faint: a sunlit patch under purple glass washed out to near white. Water and other biome-tinted surfaces (Sodium's vertex colour not grey) still pass untinted. Translucent geometry is built with NO_DUPLICATE_ANY_HIT so a face counts once. Cost unchanged at 1080p (diffuse 2.19 ms, shadows 0.15 ms). Not yet: carried entity lights through glass, and the bounce ray itself.

- **Bounce light on entities.** Entities only had the emitted light from the probes, so with the bounce on a mob in a sunlit room stayed darker than the walls around it. Each probe now also traces 4 bounce rays a frame over the whole sphere (RtEmissive's bounceRadiance, shared with the texels: the sun or moon on the surface met, and its cached light), kept as a second ambient cube (estimate 4 x radiance x cosine, the pdf being 1 / 4 pi); the entity shader adds it to the indirect light as the lighting pass does for terrain. The probes now run with either the emitted light or the bounce on. Checked with the bounce at 300% in a closed room lit by a hole in the roof: walls +4 to +5 (8-bit), a villager facing away from the sunlit patch +1, and +9 with its bounce x 10 (so it arrives, at the strength its facing gives). Probes cost 0.59 ms with the bounce on, against 0.34.

- **Glowing eyes as lights.** Mobs whose eyes texture is drawn full bright give off a little light from just in front of their eyes (EntityLights): spiders and cave spiders and endermen at level 1, phantoms 1, breezes 2, creakings 2 while their eyes glow, the ender dragon 8 at its head (lowered by 2 each from 3, 3, 4, 4 and 10 at the developer's request; copper golems 1, raised back from 0). Each is coloured as the mean of its eyes texture's drawn pixels (alpha-weighted, linear): spider 1.0 0.0 0.0, enderman 0.74 0.14 1.0, breeze 1.0 0.97 0.96. Checked at night in the dark test room: a red pool under a spider, purple around an enderman's head.

- **Entity shadows under several block lights: static fixed.** In F5 the player's shadow on the floor of a room
  with several block lights was blotchy, texel by texel (TV static). The shadowed share was averaged over about
  three frames (weight 0.3) so it could follow moving entities. Each frame's share is noisy, since every sample
  picks one of the lights. With the average kept over 50 frames instead, the blotches went away, which showed
  they were noise. Now the share keeps two averages, like the texel's light: the fast one (weight 0.3) and a slow
  one of up to 24 frames, which is the one shown. When they differ by more than 0.1, the shadow has moved, and
  the slow one jumps to the fast one. Texels whose shadow moved lately (fewer than 8 frames held) are averaged
  with 12 neighbours out to two texels when shown, instead of 4. Checked on a white concrete floor with six
  lights around the player: clean standing still, much less blotchy while moving, and no trail 0.1 s after
  stopping. Script line `perspective back|front|first` added for F5 tests.
- Copper golems' eye light is back at level 1.

- **Crash: "Index 12 out of bounds for length 12" (OpenGL backend).** The water shader's texel buffer
  (u_SectionTimeInfo) is bound at texture unit 12, after its 12 samplers. Minecraft's GL state tracks only 12
  units, so the active unit stayed out of range, and the next texture created (an empty hand's arm skin in first
  person) crashed. `GlCommandEncoderMixin` sets the active unit back to 0 after each draw's bindings when it
  is past 11. It crashed on every start in "New World (1)" with an empty hand selected; it no longer does.

- **Entity shadows under block lights: the static, fixed properly.** The two-average change above wasn't
  enough. A player idling in F5 moves its shadow a little every frame, so the share ran on the noisy fast average
  most of the time. In the developer's room (six lights, white concrete), pixels in the player's shadow that
  varied by more than 2 levels across 6 frames 0.05 s apart: 19% with TAA off, 10% with it on. The cause is too
  few samples. A texel got about 16 light samples a frame, each picking one light, and only those gave the
  shadowed share. Now, in texels where an entity shadow is about (share above 2%), up to 64 of the texel's pixels
  each trace 4 shadow samples of their own (`shadowSamples`: lights picked by their unshadowed weight,
  stratified, terrain then entity ray), counted in `sumA.w` / `sumB.w`. That is about 250 a frame for a texel
  near the camera, and the share comes from those. Result: 1.5% with TAA off, 4% with TAA on (what's left is
  mostly the player's own edges and a torch flame).
  - Cost: the trace stage went from 1.90 ms to 1.96 ms at 1080p in that room. A first version passed the cell's
    96 weights to the new function as an array argument and cost 1.5 ms more; the weights are now a global.
  - Tried first and dropped: tracing the share per pixel in GATHER (8 samples a pixel), which gave black
    speckle that TAA couldn't hide.
- **Don't stop the game during startup.** Minecraft then marks the startup unclean and resets the preferred
  graphics API to Default, which picks OpenGL: no ray tracing, and the ray-traced settings can't be turned on.
  Set `preferredGraphicsBackend:"vulkan"` in `run\options.txt` (or Video Settings) to get it back.

- **Lights end smoothly at their reach (the "big spotted area").** A glowstone placed in one corner of the dark
  test room lit the opposite corner, 26 blocks away, in big shifting blotches, worst when walking toward or away
  from it. Its faces reach 18.7 blocks (reach = sqrt(power / 0.004)); its light stopped there abruptly, and the
  light grid listed it only in cells whose nearest point was within reach. The shaders look up a cell up to half a
  cell away at random, so near the edge some samples saw the light and some didn't: blotches that reshuffled as
  texels changed level while walking, made bright by auto exposure in the dark. Now:
  - each light fades as (1 - (d / reach)^4)^2 (`reachWindow`), for its samples and its pick weights, in the
    texels' trace and the entity probes: 12% less at half its reach, half at three quarters, none at the reach;
  - cells list a light out to its reach plus half a cell's diagonal (3.5 blocks), so every point it reaches finds
    it whichever cell it looks in.
  Checked walking toward that corner with TAA on: the blotches and the hard dark band in the corner are gone, and
  that end of the room is now dark, as the glowstone no longer reaches it. Light near lights is slightly lower
  than before (the fade); the torch calibration (EntityLights.INTENSITY) wasn't redone.

- **Bounce speckle on turning into the dark.** Turning from a glowstone to the dark far side of the test room,
  the walls sparkled texel by texel (the developer's screenshot), still visibly 2.65 s later. There the bounce is
  the only light, and it comes mostly from the bright patch around the glowstone, which few bounce rays find.
  Each texel's average stayed noisy, worst for texels just come into view, and auto exposure brightened it in the
  dark. With bounce off it was clean. Now GATHER averages a texel's bounce with up to 12 texels around it on the
  same face (2 texels out, the diagonals, and 4 out), each weighed by the frames it holds (up to 16), so a texel
  just seen counts little. Same turn, TAA on: speckle (high-pass std over the walls) 4.7 to 2.5 levels just after
  turning, 5.1 to 3.2 after 2.65 s (what's left is the stone texture). Cost: GATHER from about 0.15 ms to
  0.4 ms at 1080p. The test turns in small yaw steps with auto exposure on (no `exposure lock`).

- **Bounce cells replace the neighbour average.** The 12-tap average above traded the speckle for a fixed
  pattern (a grid and cross-hatching on the floor, a brushed look on the walls): sparse fixed taps over
  independent noisy texels. The noise is now fixed where it starts. The bounce is gathered in cells two levels
  coarser than the texels (`bounceKey`: a quarter of a block for level 0 texels, at most a block), entries of
  their own fed by every pixel inside (each pixel's samples added at once, `addBounceSamples`), so a cell gets
  about 16 times a texel's samples. GATHER blends the four nearest cells bilinearly on axis-aligned faces, each
  weighed by the frames it holds (one cell on other surfaces). Texels still keep their own bounce for bounce
  rays to read (one lookup in `bounceRadiance`; reading the cells there cost a second hash lookup per ray).
  Same turn: no pattern, speckle (high-pass std) 2.1 just after turning and 2.8 after 2.65 s (4.7 and 5.1 before
  any fix). Bounce detail finer than a quarter of a block (right into corners) is lost.
  - Cost: whole frames 13.09 ms against 12.94 ms (60 s at the developer's spot, 1080p, uncapped). The per-stage
    GPU timers jumped by about 1 ms partway through some runs while frame times didn't change, so compare frame
    times (`frametimes`), not the stage timers alone.

- **Carried lights fade like block lights; eye lights checked in game.**
  - The calibration (gain matched Bedrock a block from glowstone) is unaffected by the reach fade: at a block from
    an 18.7-block light the fade is 1.0000. Lights carried by entities now fade with the same curve (`reachWindow`,
    and in entity.fsh), so a dropped torch and a placed one fall off alike.
  - A dropped item's light sat a quarter block up: the floor took it at a grazing angle, a small hot pool. It is
    now at a placed torch's flame height (0.55).
  - Eye lights are held off within the mob's half width (+0.15): the phantom glowed green all over and the copper
    golem lit itself up. The shaders hold every carried light off within its radius (at least a quarter block).
  - The ender dragon's head part isn't moved without AI; when it is far from the dragon (or at the origin) the
    eye light goes 6 blocks in front of it instead. Checked: purple glow around the dragon.
  - Checked in a dark box (z 30 to 60): phantom (green), copper golem (amber), dragon (purple). The creaking's
    eyes glow only while it is active, so a creaking without AI showed none, as expected.

- **Carried light: through glass, bounced, and shadowed on entities.**
  - Through stained glass: the rays testing whether a texel sees a carried light (`entityLightReaches`) take the
    glass's colour (`transmittance`). The colour of the rays that got through is kept per texel (TexelCache's new
    D: `sumD`, `fastD`; entries 160 to 192 bytes, 402 MB for 2^21) and tints the carried light when shown.
    Checked: an armor stand holding a torch behind purple glass casts a purple pool on the floor in front.
  - Bounced: bounce rays add the carried lights at the surface they meet (`bounceRadiance`, unshadowed there), for
    the texels and the entity probes.
  - Shadowed on entities: each probe measures how much of each of the first 8 carried lights it sees through the
    terrain (2 rays a frame, averaged at half weight), kept in the probe atlas's alphas that entities didn't read
    (faces 2 to 5 and 8 to 11). entity.fsh blends them as it blends the light (`rtCarriedSeen`). Checked: a
    zombie behind a stone wall from the torch is no longer lit (22.5 against 20.6 with carried lights off), one on
    the glass side is (29.8). Entities lit through glass get the light untinted (one value a light per probe).
  - A first version blended the share into alphas the face loop had just overwritten with the frames held: every
    probe read as seeing the light. Found by drawing the share on the entities.

- **Bounce: through glass, entity colours, sky light (option).**
  - A bounce ray that crosses translucent terrain (stained glass) takes its colour: the first ray notes the
    crossing, and only then a second (`transmittance`) to the surface met.
  - Entities bounce their texture's colour: EntityGeometry reads each tagged draw's texture (reflection on
    RenderType.state and RenderSetup.textures), averages its drawn pixels (linear, by alpha, cached until the
    resources reload), and multiplies the copied vertex colours by it. A texture it can't read (a downloaded
    skin) counts as a middling grey, as every entity did before.
  - Sky light bounced (off by default; `rtsky on|off`, "Sky light bounced" on the options page, saved): bounce
    rays that reach the sky bring back Bedrock's sky ambient colour as radiance, so a surface open to the whole
    sky gets what Bedrock's term gives it; the lighting pass and entity.fsh then leave Bedrock's sky term out.
    Rays leaving through water lose e^(-0.15 a block). Checked by day: the open landscape is unchanged (mean
    146.3 off, 143.5 on; walls a little darker, seeing half the sky), the closed test box unchanged, the seabed
    close to before (69.7, 62.3). Without the water loss the seabed went flat cyan.

- **Glossy: the lights' highlights and the bounce's glossy part.** Each texel also keeps where its light comes
  from (TexelCache's E, entries now 224 bytes): the mean of its samples' directions, emitted and bounced, weighed
  by their light, over up to 16 frames. Its length is how much the light comes from one way. GATHER writes it as a
  third section of its output (three times the width now), and the lighting pass adds a GGX highlight of the
  texel's traced light (emitted and bounced) from that direction, times that length: f_spec(l) x E. Smooth and
  metal surfaces now reflect lights that aren't on screen (SSR only had those on screen), and the bounce from a
  bright wall glints on a polished floor. Checked on iron and gold floors with a lantern and a torch: a streak of
  the torch's light on the iron toward the camera, a sheen around the lantern on the gold. One direction a texel:
  two lights on opposite sides blur into a weaker highlight between them.

- **Fog and water haze lit by the traced light.** The light the air (lighting/volume.fsh) and the water haze
  (the lighting pass's waterHaze) scatter used Bedrock's block light. They now take the entity probes' light
  averaged over all directions there (include/rt_probes.glsl, shared with entity.fsh: `rtProbesAverage`,
  `rtScatteredBlockLight`), emitted and bounced, in place of it or over the share kept, held to twice Bedrock's
  term. Uncapped, with the camera 3 blocks over a lava pool at night, the haze tinted the whole screen, the far
  sky too. Checked: a soft orange glow in the air over lava, as before but from the traced light (so walls and
  glass shape it), and sea lanterns on the seabed at night. The water surface shader itself uses no block light
  (what's under it comes from the lit scene behind).

- **Shadows: exports trace them; far terrain in the scene.**
  - Exports trace the sun's and moon's shadows even with the shadow maps chosen for play ("Ray-traced shadows"
    under Exports on the options page, on by default, saved); the scene is switched on when an export starts.
  - Distant Horizons' terrain past the loaded chunks is in the scene (raytrace/DistantField): the height map the
    shadow march uses (render/DistantHeights, a height every 8 blocks) as columns, a top and walls down to lower
    neighbours, 128 cells (1 km) around the camera, leaving out the loaded chunks. An instance of kind 2 under the
    terrain mask, in the entities' vertex layout, so the shaders take it as opaque with its top block's colour as
    the bounce's albedo: far hills shade the near terrain from a low sun, and bounce rays meet them. 167 424 quads
    in the test world. The columns are made on a worker (40 to 90 ms on the render thread made a hitch); the
    upload and build take about 13 ms on the render thread, after the camera moves 128 blocks or every 30 s while
    the map fills in. DH's own pixels are still shaded by the height-map march, not by rays.
  - The hand and the item in it stay out: in third person they are the player model, which the scene has; in
    first person they are drawn in screen space, not in the world, and Bedrock doesn't shadow them either.

- **Scene: sections compacted; the light grid rebuilt less.**
  - Section structures are built with compaction allowed and their compacted size queried; once the GPU has run
    the build (the query ready, read without waiting), each still in use is copied into a structure of that size
    and the first freed (SectionGeometry.compact). The test world: 74 MB for 809 sections, against 136 MB.
  - The light grid (EmissiveLights) is rebuilt only once the camera is 2 cells (8 blocks) from where it was built,
    not at every cell boundary: in exports that was every frame the camera moved, up to 10 ms of CPU near lava.
    The grid reaches 48 blocks each way and a light at most 32, so it still covers the camera's surroundings.
  - Particles stay out of the scene: hundreds of tiny quads living a second, a structure rebuilt every frame, for
    shadows too small to see. Their own lighting is fixed in the lighting itself (dark particles at night).

- **Particles lit as entities are (no longer black at night).** Minecraft drew particles with its lightmap into
  the graded image: smoke over lava at night came out nearly black against the lava our lighting and exposure
  make bright. Each particle pipeline drawn in the level's main pass now gets a variant (render/ParticlePass,
  QuadParticleFeatureRendererMixin's drawLayers hooks): Minecraft's vertex (particle/particle.vsh) feeding the
  entities' fragment shader built with PARTICLE (normal towards the camera, no overlay, alpha cutout 0.1). Lit by
  the sun and moon, the sky, and the block light or the traced light (held to twice Bedrock's term: by day smoke
  beside lava came out orange in full sun), through water and fog, exposed and graded with the frame. Particles
  Minecraft draws full bright (block and sky light 15: flames, embers) glow as they are; smoke beside lava under
  open sky is 15 and 15 too, and glows light grey. Checked over a lava pool: smoke amber at night, light warm grey
  by day.
- Minecraft's round blob shadow under entities was already dropped while entities cast real shadows
  (EntityPass.isBlobShadow, as Vibrant Visuals draws none); the one seen in a test was on the OpenGL fallback,
  without shadow maps.

- **Falling water, looked at (2026-11-20), left as it is.** A waterfall down a stone pillar, by day and by night:
  the falling sheets carry water_flow's streaked normals, and their reflections break up on the texel grid as
  Bedrock's notes say they should (bedrock-renderer-notes.md, water texture set). At night next to a glowstone the
  sheet looked teal: that is the glowstone-lit stone behind it seen through the water (water takes the red out).
  The lip where the water spills over shows a dark wedge: the sloped surface's underside seen from below,
  reflecting the ground. A path capped at a block for side faces changed nothing visible and was dropped.
  What the developer finds wrong with falling water is still to be described.
- **Render scale (TAAU's upscaling), left out.** The PC presets ask for 720p (low), 1080p, 1440p and 2160p
  (ultra) as the render target; on a 1080p screen every preset but low renders at native resolution, as this
  renderer does. Rendering below native would mean resizing Minecraft's main target under every pass, Distant
  Horizons, Flashback and the GUI, for no difference at the developer's settings. The TAA pass itself is
  Bedrock's TAAU at native resolution.

- **A real Flashback export, scripted.** Script lines `replay <file>` (Flashback.openReplayWorld) and
  `export <folder> <start tick> <end tick> <width> <height>` (an ExportSettings for a PNG sequence at 20 fps, no
  audio, from the camera where it is, run as Flashback's export window runs it), both by reflection since
  Flashback is runtime only; `wait`, `replay` and `quit` lines now also run at the title screen. The sample
  recording (run/flashback/replays/Sample_Recording.zip, 74 ticks) exported to 73 frames at 960x540 in about 6 s
  with the offline preset: Bedrock's lighting, traced shadows (on in exports by default), the moving player
  motion-blurred by the sub-frames. With an audio codec set, the image muxer wrote the audio packets as .png files
  among the frames. The developer's own replays are still to be exported.

- **The haze's traced light, precomputed (10 ms a frame).** A final check of the day's work found whole frames at
  24.5 ms against 12.9 ms (the developer's spot, 1080p, uncapped; the ray-traced passes themselves unchanged).
  The fog volume's every step averaged eight probes' twelve faces (96 reads). The probe pass now writes each
  probe's light from every direction as a thirteenth texel (the atlas 13 texels a probe), read once a probe:
  15.0 ms. The day's additions together (glossy highlights, carried light's shadows and bounce, the haze, the
  particles, the far terrain) cost about 2 ms a frame. Same checks after it: the shadow flicker in the
  developer's spot 4.5% (TAA off) and 5.3% (on) of pixels, the turn's speckle 2.4 and 3.0, the carried-light test
  unchanged. (With the room full of mobs spawned in the dark, the first run read 17% and 25 ms: the test now
  clears them and turns mob spawning off in the test world.)

**Status (2026-11-24):** the "Still to do" lists above are history. Done since: cutout alpha-testing, section
compaction, Distant Horizons' terrain in the scene (DistantField), exports tracing shadows, emissive and moving
entity lights, glowing eyes, carried light through glass, bounced and shadowed on entities, the bounce through
glass with entity colours and sky light (option), glossy highlights and bounce, the fog and haze lit by the
traced light, and the light grid rebuilt less. Left out on purpose: particles in the scene (tiny, short-lived
shadows), Distant Horizons' own pixels traced (DistantField is the same 8-block height map their march walks, so
rays would give the same shadow) and the first-person hand in the traced scene (it is drawn in screen space).

**Later, outside ray tracing:** take a look at vertical (falling) water. The player asked for this on
2026-11-19 and deferred it to stay on ray tracing; what looks wrong with it is still to be described.

**Stable light for exports (2026-11-23).** The bounce never looked steady in caves: it shuffled and shifted
in hue where nothing changed, and lava's light was speckled. Changes:
- **No noise-triggered resets in exports.** The fast-average reset fired on bursts of noise (a few bounce rays
  finding a bright patch, lava's animated glow) and swapped a settled history for six frames' worth. In exports
  every world change is reported and wipes the texels near it, so the reset is off there; while playing it now
  needs 5 standard deviations and a twelfth of the light.
- **Several passes per sub-frame in exports** (4), each adding its samples and carrying the light one bounce
  further, with a history of 1024 passes (32 output frames at 8 sub-frames). While playing the history is 2 s
  of frames (16 to 240).
- **Cubic B-spline over 4 x 4 bounce cells** in GATHER instead of a bilinear blend of 2 x 2: no creases between
  cells and four times the samples behind each pixel.
- **Lava's light from the atlas's third mip level**: its texture's dark crust and bright streaks made every
  sample of its light a gamble.
- **Glow lichen** glows over its whole quad at 0.15 of its light level, in its brightest marked texel's colour
  (its berries'), and reaches at least its light level in blocks.
- **Stained glass** tints more: its hue deepened (power 1.5) and weighed 1.4 times its alpha's square root.

**Export crash, out of GPU memory (2026-11-23).** The developer's first export after the four-passes change
crashed with VK_ERROR_OUT_OF_DEVICE_MEMORY. Every FrameCompute dispatch had a slot with its own output buffer,
and a slot is only reused once the renderpearl submission it ran in has finished; an export's sub-frames and
passes (8 x 4 diffuse-light dispatches, plus the shadows and entity probes) all go in one submission, each with a
buffer three screens wide. The output buffer is now one per FrameCompute (dispatches run in order on one queue,
behind full barriers). Check: the developer's replay exported at 3840x2160, 60 frames, GPU memory flat at
4.8 GB through the export.

**Lights stopped in a sphere (2026-11-23).** Block lights lit a disc around themselves with a hard edge and no
traced light past it (seen in a sealed 30-block stone box: glowstone a disc on the wall, a torch almost nothing).
Two causes. The shaders pick a light by reachOf(power), but last round's dim lights (glow lichen) carried a longer
reach of their light level: past the power's reach they were never picked. And the reach itself, where the
estimate power / d^2 falls to CUTOFF 0.004, was bright enough to see under auto exposure in the dark. Now the
reach is the power's alone, CUTOFF 0.0003 and MAX_REACH 64 (the light grid 32 cells tall to hold it, changes
wiping 40 blocks around): in the box every light fades out with no edge. The bigger grid took 271 ms to build in
the lava cave (2573 lights); a full cell's weakest entry is kept and the z-slices and table built in parallel:
50 ms.

**Export crash at 64 sub-frames (2026-11-23).** The developer's export crashed with renderpearl's "5s timeout
reached when waiting for VK semaphore": at 64 sub-frames and four light passes each, one output frame was 256
passes in one submission. Now each sub-frame is its own submission (GameRendererMixin submits after every
sub-frame but the last), and the passes are 32 an output frame shared among the sub-frames, at least one each
(4 at 8 sub-frames, as before). Check: the developer's replay at 3840x2160 with 64 sub-frames, 20 frames in 14 s,
frames clean.

**Each block's light by its Java light level (2026-11-23).** The developer asked that all of a block's glowing
texels together give off its Java light level's worth. BlockEmission works it out per block state from the whole
model (faces another block hides included; a fluid a cube of its texture): its mode (TEXELS where Bedrock marks
texels at 0.1 or more, MASKED where only faintly as glow lichen's berries, ALL_OVER where not at all as lava),
its output (glow luminance x area), and a scale to glowstone's output times (level / 15)^2 (the reach then goes
as the level, as Java's does). Each light carries the scale and mode in a sixth vec4; lightGlow multiplies by it.
Blocks with no Java light give no traced light. Measured: glowstone scale 1, torch 23.6 (its flame alone), sea
lantern 0.50, lava 0.15 a face (a pool's top a sixth of a block), glow lichen 0.15 a face. In the dark box a
torch now lights the room; the lava cave is darker than before. Seen on the way: swapping one light block for
another mid-scene left a sharp-edged dome of the old light's history for a while; a light placed before the
scene starts fades smoothly. Fixed 2026-11-24: an edit counted for 1.5 s of wall-clock time only, and in exports a
frame takes seconds, so the rebuild after it came too late to wipe the texels around it (ChunkChanges now also
counts 120 drawn frames). Checked offline: glowstone swapped for a sea lantern, then removed, leaves no light.

**Glowing block edges in exports (2026-11-23).** The developer's export of their deepslate cave showed a grey-white
line along the edges and seams of every block (camera keyframe 0 of their replay, -397 -42 -70, at noon). Only in
exports, only with the bounce on, and gone with the bounce rays' sun and sky both left out. Drawing escaped bounce
rays in blue put them in strips along the edges. The trace stage moved each pixel's point to its texel's centre,
and a point a hair off its face (a wall's top row, seen from below) landed in the next row of texels, the
ceiling's, whose centre is inside the ceiling's rock. Rays from there met no faces (those between solid blocks
aren't drawn) and got out: to the sky (sky bounce), or to a surface the sun reached through the rock. Exports
use the finest texels (a sixteenth of a block), so the edge rows were all such texels. Now the texel comes from
the point pulled 0.02 blocks towards the camera (which saw it through the air), on its face's plane. And, as
Bedrock does: no sun on a bounce ray's hit without sky light there, and no sky for a bounce ray from a surface
without sky light. Check: the same view at noon, the edge lines gone; a faint grey remains at the tops of some
ledges in that big cave.

That check was wrong: the lines were dimmer, not gone. They stood out most in a deepslate room with ledges at the
replay's starting spot (-400.3 -41 -64.3, yaw 122), bright along the ledges' top edges and the corners. Switching
parts off one at a time: gone with the sky bounce off, there with block light off, so sky light on surfaces with
none. surfaceSky's short ray into the face found no face at those texels (their point just inside the rock) and
fell back to "sky", so the rays leaking into the rock counted as sky again. Now, when the short ray finds nothing,
the first face along the normal decides: from inside the rock, the back of the cave's own face, with the cave's
sky light (none); in the open, nothing met, so sky. Check (export lighting forced on, unbrightened): the room's
lines gone; a sunlit outdoor view of the test room the same as before.

**Export speed and settled texels (2026-11-24).** The developer's export (1920 x 1080 at 120 fps, 16 sub-frames,
16 samples) ran at about 2.5-3 s a frame: 32 trace passes a frame at some 72 ms each, plus the level drawn 16
times. Expected for those settings. Tried: a texel whose history is full traces in only 4 of the 32 passes (its
bounce cell too), as a full history averages its last 1024 passes whichever they are. Flashback's warm-up frames
fill the histories before the first frame, so it skips from the start. Measured on the replay's camera path
(1280 x 720, 200 ticks): 315 s down to 209 s; frames alike side by side but not the same: up to 3% darker in
places, the light on lava and on the moving player a little different (the light from before is forgotten eight
times slower). So it is a setting, off by default: settings.json's exportSkipSettled.

Found on the way: an export started by ScriptRunner's export line never switched the offline preset on (Flashback
switches its flawless-frames activator from its export screen, not the job), so scripted exports drew one sample a
frame with one trace pass: tests of exports made that way before now were not of the export's light. The export
line now forces the preset for the export's length.

The sky's bounce under cover (2026-11-30): surfaceSky said whether a texel's surface sees the sky at all, by the
brightest corner of its face's Sodium sky light, all or nothing per face. In a room lit from its side under a
floating build (-601 141 1.6, yaw 47.5), the bounce went out at the block where the sky light falls to none: a
hard-edged dark patch with a block-shaped corner on the floor and the back wall, while a face with one corner
touching brighter air was lit whole. Now the level is read where the short ray meets the face (between its
corners, at the texel's point) and fades in over its first half level, so the edge follows the light's fall-off,
one value per texel. (Faded over two levels, most of that room, at sky light 1 or 2, went much darker.)

Bright strips down block corners there too: the small block's corner had a sky-blue strip a few texels wide, smooth
across them, and under it a line one pixel wide. Pixels on a block's corner can carry one face's normal with their
point just past that face's edge, in the air; they fed bounce cells in the face's plane past its edge with the
light their rays found round the corner, and read them back (the line), and the B-spline over the 4 x 4 nearest
cells blended those cells into the face beside them (the strip). Now a pixel whose short ray into its face meets
nothing feeds no bounce cell, and with no stray cells the B-spline has nothing to blend in. (Limiting the B-spline
to the pixel's own block as well cut the bounce off sharply at every block edge: a hard-edged light cutoff in the
room's corner. Without the limit the corner stayed clean.)

The sky's bounce deep in a room (2026-11-30): faded by the texel's Minecraft sky light, the bounce still went out
where that falls to none, some 15 blocks from the air, though the texels' rays still found the room's opening.
Inside the light volume a bounce ray that meets no face is now walked block by block through it (reachesSky): it
counts as sky unless it crosses a solid block (it slipped through rock Sodium built no faces for) or leaves the
volume through air with no sky light (a tall cave's). The sky-light fade applies only past the volume. The volume
is the emitted light's binding 10 (EntityProbes shares it). Not yet checked in a cave where rays leak.
