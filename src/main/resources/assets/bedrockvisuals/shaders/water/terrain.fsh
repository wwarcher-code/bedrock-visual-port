#version 460 core

// Water variant of Sodium's terrain fragment shader, for the translucent layer in each of Minecraft's OIT
// stages. Glass, ice and other translucent blocks come out exactly as Sodium draws them. Water (its still
// and flowing sprites) is shaded as Bedrock's Vibrant Visuals water: clear water that absorbs light along
// the path to whatever lies beneath (read from the G-buffer's depth), screen-space reflections of the scene
// falling back to the sky, weighted by Fresnel, a sun glint, and light scattered back out of the water.
// Every stage must see the same opacity, so it depends only on geometry, depth and the water settings
// (WaterPass.java).

#include <sodium:globals.glsl>
#include <sodium:fog.glsl>
#include <sodium:chunk_material.glsl>
#include <minecraft:oit.glsl>
#include <bedrockvisuals:common.glsl>
#define SKY_PROBE SkyProbe
#define SKY_ONLY_PROBE SkyOnlyProbe
#include <bedrockvisuals:sky.glsl>
#define LOCAL_EXPOSURE_APPLY
#include <bedrockvisuals:local_exposure.glsl>

layout(location = 0) in vec4 v_Color;
layout(location = 1) in vec2 v_TexCoord;
layout(location = 2) in vec2 v_FragDistance;
layout(location = 3) in float fadeFactor;
layout(location = 4) in vec2 v_LightCoord;
layout(location = 5) in vec3 v_Position;
layout(location = 6) flat in vec2 v_FaceTexCoord; // which sprite the face shows (terrain.vsh)

uniform sampler2D u_BlockTex;
uniform sampler2D u_GBufferDepth;  // opaque terrain behind the water, reversed depth, 0 where there is none
uniform sampler2D u_SceneColor;    // the lit opaque scene (sky and terrain), copied before translucency
uniform sampler2D u_LitFlags;      // the lighting pass's HDR scene: alpha 0.5 where it dimmed what's under water
uniform sampler2D u_Reflections;   // this frame's resolved reflections (ReflectionPass): rgb premultiplied by alpha,
                                   // alpha -2 where it found no water (the water marches its own there)

layout(std140) uniform WaterData {
    vec4 StillRect;   // u0, v0, u1, v1 of the water_still sprite in the block atlas
    vec4 FlowRect;    // the same for water_flow
    vec4 Absorption;  // per block, linear RGB
    vec4 Scattering;  // per block, linear RGB; w: 1 when water shading is on
    vec4 Animation;   // x: the surface maps' frame, with its fraction (blended), y: frames in them; z: 1 when u_BrdfLut is Bedrock's;
                      // w: past this horizontal distance, side faces are dropped (0: never)
    vec4 OverlayRect; // the same for water_overlay: water's side faces against see-through blocks (leaves, glass)
    vec4 WaveParams0; // Bedrock's waves (WaterPass.putWaves): enabled, frequency, octaves, depth
    vec4 WaveParams1; // speed, shape, pull, mix
    vec4 WaveParams2; // frequency scaling, speed scaling, time (s)
    vec4 WaveOrigin;  // xz: the camera from the waves' floating origin
};
#include <bedrockvisuals:water_waves.glsl>

// Bedrock's split-sum BRDF table (BrdfLut.java), read as DeferredIndirectSpecular reads it.
uniform sampler2D u_BrdfLut;
// The water column map (WaterColumns.java): which surfaces the lighting pass dimmed for the water above them.
uniform sampler2D WaterColumnMap;
#define WATER_COLUMNS WaterColumnMap
#include <bedrockvisuals:water_columns.glsl>
uniform sampler2D LightVolumeMap; // the blocks around the camera (LightVolume.java): where the water is, for waterExit
#define LIGHT_VOLUME LightVolumeMap
#include <bedrockvisuals:light_volume.glsl>
// The outer shadow cascade and the cloud cells, for the volumetric fog in front of the surface.
uniform sampler2D DistantDepth;     // Distant Horizons' ground this frame (LightingPass.java), when it is lit
layout(std140) uniform DistantData {
    mat4 DistantInverseProjection; // Distant Horizons' clip space to its view space
    vec4 DistantParams;            // x: its terrain is lit here, y: reversed depth, z: [0, 1] clip depth
    vec4 DistantLightmap;
};
uniform sampler2D u_ShadowMap3;
uniform sampler2D u_CloudShadowMap;

// Bedrock's water_still_grey normal map and MERS (WaterSurfaceMaps.java): strips of 16x16 frames.
uniform sampler2D u_WaterNormal;
uniform sampler2D u_WaterMers;
uniform sampler2D u_WaterFlowNormal; // Bedrock's flowing water maps (water_flow_grey), for the flowing sprite
uniform sampler2D u_WaterFlowMers;

#ifndef OIT_ALPHA_ONLY
layout(location = 0) out vec4 fragColor;
#endif

// Water's reflectance looking straight down; about 2% for an air-water surface.
const float WATER_F0 = 0.02;
// Light path assumed where nothing opaque lies behind the water (open sea, beyond the terrain).
const float BOTTOMLESS = 64.0;

vec4 calculateFinalColor(vec4 color) {
    #ifdef OIT_ACCUMULATE
        color = sampleColorForAccumulation(color);
        vec4 fogColor = vec4(u_FogColor.rgb * color.a, u_FogColor.a);
    #else
        vec4 fogColor = u_FogColor;
    #endif

    #ifdef OIT_ALPHA_ONLY
    float factor = 1.0;
    #else
    float factor = fadeFactor;
    #endif

    return _linearFog(color, v_FragDistance, fogColor, u_EnvironmentFog, u_RenderFog, factor);
}

vec4 sampleNearest(sampler2D source, vec2 uv, vec2 pixelSize, vec2 du, vec2 dv, vec2 texelScreenSize) {
    vec2 uvTexelCoords = uv / pixelSize;
    vec2 texelCenter = round(uvTexelCoords) - 0.5f;
    vec2 texelOffset = uvTexelCoords - texelCenter;
    texelOffset = (texelOffset - 0.5f) * pixelSize / texelScreenSize + 0.5f;
    texelOffset = clamp(texelOffset, 0.0f, 1.0f);
    uv = (texelCenter + texelOffset) * pixelSize;
    return textureGrad(source, uv, du, dv);
}

vec4 sampleNearest(sampler2D source, vec2 uv, vec2 pixelSize) {
    vec2 du = dFdx(uv);
    vec2 dv = dFdy(uv);
    vec2 texelScreenSize = sqrt(du * du + dv * dv);
    return sampleNearest(source, uv, pixelSize, du, dv, texelScreenSize);
}

vec4 sampleRGSS(sampler2D source, vec2 uv, vec2 pixelSize) {
    vec2 du = dFdx(uv);
    vec2 dv = dFdy(uv);
    vec2 texelScreenSize = sqrt(du * du + dv * dv);
    float maxTexelSize = max(texelScreenSize.x, texelScreenSize.y);
    float minPixelSize = min(pixelSize.x, pixelSize.y);
    float blendFactor = smoothstep(minPixelSize, minPixelSize * 2.0, maxTexelSize);
    float effectiveDerivative = sqrt(min(length(du), length(dv)) * max(length(du), length(dv)));
    float mipLevelExact = max(0.0, log2(effectiveDerivative / minPixelSize));
    const vec2 offsets[4] = vec2[](vec2(0.125, 0.375), vec2(-0.125, -0.375), vec2(0.375, -0.125), vec2(-0.375, 0.125));
    vec4 rgssColor = vec4(0.0);
    for (int i = 0; i < 4; ++i) {
        rgssColor += textureLod(source, uv + offsets[i] * pixelSize, mipLevelExact);
    }
    rgssColor *= 0.25;
    vec4 nearestColor = sampleNearest(source, uv, pixelSize, du, dv, texelScreenSize);
    return mix(nearestColor, rgssColor, blendFactor);
}

bool inRect(vec2 uv, vec4 rect) {
    return all(greaterThanEqual(uv, rect.xy)) && all(lessThanEqual(uv, rect.zw));
}

bool isWater() {
    return Scattering.w > 0.5 && (inRect(v_FaceTexCoord, StillRect) || inRect(v_FaceTexCoord, FlowRect)
            || inRect(v_FaceTexCoord, OverlayRect));
}

// Distance from the camera along the view axis, from a depth value. With w = -z, depth = (P22 z + P32) / -z,
// so -z = P32 / (depth + P22); this holds for reversed and infinite projections alike.
float viewDistance(float depth) {
    return u_ProjectionMatrix[3][2] / (depth + u_ProjectionMatrix[2][2]);
}

struct WaterSurface {
    vec3 n;              // with the surface map's per-texel tilt
    bool top;            // a face that looks up (or down, from under water): the reflection pass's surfaces
    float roughness;     // the surface map's per-texel roughness
    float metalness;     // the surface map's per-texel metalness, as the G-buffer stores it
    vec3 v;
    float fresnel;
    vec3 transmittance;  // along the path from the surface to the bottom
    float path;          // blocks of water from the surface to the bottom along the view
    float behindPath;    // blocks from the surface to what's drawn opaque behind it (BOTTOMLESS for none)
    float beneathSky;    // the sky light of the water over what's beneath (water_columns.glsl), or -1 if unmapped
    float beneathLit;    // 1 where what's beneath is in sunlight (the outer cascade), 0 in shade
    bool scatters;       // the water's in-scattered light is this pass's to add (the lighting pass's map missed it)
    float opacity;       // what the OIT stages blend with; the same in every stage
    bool flagged;        // the lighting pass dimmed what's beneath (its HDR alpha says so)
    bool bottomless;     // nothing drawn beneath it, neither Java's terrain nor Distant Horizons'
};

// The water face's normal, turned towards the camera (set in waterSurface): the reflection marches take no hit
// behind its plane. A mirror ray leaves the face on the camera's side, so a hit behind it is what lies beyond
// the water seen through it (Java's depth holds no water): the blocks under a pool's surface reflected as tall
// streaks over it.
vec3 reflectingFace = vec3(0.0, 1.0, 0.0);

// How many of the surface map's texels one pixel spans (set in main from the UV derivatives).
float surfaceFootprint = 1.0;

// This texel's normal and MERS from Bedrock's surface maps at the animation's time: between the flipbook's
// two frames around it, blended. Stepped a whole frame every 2 ticks, every texel's normal turned at once, and
// the mirror rays of the water near a shore jumped between the shore and the sky beyond it ten times a second
// (the flicker test: the reflections were steady with the ripples held still and popped as they moved).
// Bedrock's surface moves continuously. The water sprite's UVs cover 16 texels per block (32 for the flowing
// sprite, which spans two).
void surfaceTexelOf(int frame, out vec3 tangentNormal, out vec4 mers);

// The flowing sprite (falling water's sides, sloped surfaces) reads Bedrock's flowing water maps, whose frames
// run the ripples along the flow; still water's maps there rippled the sides in place like the surface on top.
bool flowingTexel() {
    return !inRect(v_FaceTexCoord, StillRect) && inRect(v_FaceTexCoord, FlowRect);
}

void surfaceTexel(out vec3 tangentNormal, out float roughness, out float metalness) {
    ivec2 flowSize = textureSize(u_WaterFlowNormal, 0);
    float frames = flowingTexel() ? max(float(flowSize.y / max(flowSize.x, 1)), 1.0) : max(Animation.y, 1.0);
    float time = mod(Animation.x, frames);
    int f0 = int(floor(time));
    int f1 = int(mod(float(f0 + 1), frames));
    vec3 n0;
    vec3 n1;
    vec4 m0;
    vec4 m1;
    surfaceTexelOf(f0, n0, m0);
    surfaceTexelOf(f1, n1, m1);
    float t = time - float(f0);
    tangentNormal = normalize(mix(n0, n1, t));
    vec4 mers = mix(m0, m1, t);
    roughness = mers.b;
    // Bedrock's G-buffer keeps metalness in the colour target's alpha as 0.5 + 0.498 m, which
    // DeferredIndirectSpecular reads back as saturate((a - 0.502) × 2.0079): water's 0.0706 becomes 0.0667.
    metalness = clamp((0.5 + 0.498 * mers.r - 0.50196) * 2.00787, 0.0, 1.0);
}

void mapTexel(sampler2D normals, sampler2D merses, int frame, out vec3 tangentNormal, out vec4 mers);

void surfaceTexelOf(int frame, out vec3 tangentNormal, out vec4 mers) {
    if (flowingTexel()) {
        mapTexel(u_WaterFlowNormal, u_WaterFlowMers, frame, tangentNormal, mers);
    } else {
        mapTexel(u_WaterNormal, u_WaterMers, frame, tangentNormal, mers);
    }
}

void mapTexel(sampler2D normals, sampler2D merses, int frame, out vec3 tangentNormal, out vec4 mers) {
    vec4 rect = inRect(v_FaceTexCoord, StillRect) ? StillRect : inRect(v_FaceTexCoord, FlowRect) ? FlowRect : OverlayRect;
    vec2 local = (v_TexCoord - rect.xy) / max(rect.zw - rect.xy, vec2(1e-6));
    float spriteTexels = max(round((rect.z - rect.x) / u_TexelSize.x), 1.0);
    ivec2 mapSize = textureSize(normals, 0);
    int frameSize = max(mapSize.x, 1);
    ivec2 texel = ivec2(mod(floor(local * spriteTexels), float(frameSize)));
    texel.y += frame * frameSize;
    texel = clamp(texel, ivec2(0), mapSize - 1);
    // The mip level for the texels this pixel spans (the maps carry a chain down to a texel per frame), read
    // nearest within it as the base level is: far off, the ripples average out as Bedrock's do.
    // Between the two levels around it, blended, as trilinear sampling would: a whole level per pixel stepped
    // with distance and striped distant water in bands of more and less ripple.
    float level = clamp(log2(max(surfaceFootprint, 1.0)), 0.0, log2(float(frameSize)));
    int lod = int(floor(level));
    int lodUp = min(lod + 1, int(log2(float(frameSize))));
    float blend = level - float(lod);
    ivec2 near = texel >> lod;
    ivec2 far = texel >> lodUp;
    vec3 n0 = texelFetch(normals, near, lod).xyz * 2.0 - 1.0;
    vec3 n1 = texelFetch(normals, far, lodUp).xyz * 2.0 - 1.0;
    tangentNormal = mix(n0, n1, blend);
    // The MERS strip may be smaller than the normals' (flowing water's: 16 a frame against 32).
    int mersFrame = max(textureSize(merses, 0).x, 1);
    ivec2 mersTexel = ivec2(texel.x * mersFrame / frameSize, (texel.y - frame * frameSize) * mersFrame / frameSize
            + frame * mersFrame);
    int mersLevels = int(log2(float(mersFrame)));
    int mLod = min(lod, mersLevels);
    int mLodUp = min(lodUp, mersLevels);
    mers = mix(texelFetch(merses, mersTexel >> mLod, mLod), texelFetch(merses, mersTexel >> mLodUp, mLodUp), blend);
}

// Defined with the surface fog below: the outer cascade's shadow test at p.
float surfaceFogShadow(vec3 p);
// Defined with the reflections below: Distant Horizons' ground at a texture and a clip position.
float distantDistanceAt(vec2 uv, vec2 ndcXy);

// How far the view runs through water from the surface at entry (camera-relative) along dir before it leaves
// the water, up to path (returned when it doesn't leave sooner, or where nothing can tell): around the camera
// by the water blocks in the light volume, farther out by the water column map (which holds only each
// column's top body of water: a cave's waterfall under the sea went by the sea's). Bedrock's volumetric fog
// holds its water medium between the water's front and back depths; this stands in for those.
const float WATER_EXIT_STEP = 0.25;
const int WATER_EXIT_STEPS = 64;
// Whether the camera-relative point p holds water, as far as can be told (waterExit): known 1 water, 0 not;
// unknown -1 (outside the light volume and the column map, or in a column whose chunk the map doesn't hold).
float waterKnownAt(vec3 p) {
    if (inLightVolume(p)) {
        return waterBlockAt(p) ? 1.0 : 0.0;
    }
    if (max(abs(p.x), abs(p.z)) > WATER_COLUMN_RANGE - 16.0) {
        return -1.0;
    }
    if (depthBelowWaterSurface(p) >= 0.0) {
        return 1.0;
    }
    WaterColumn c;
    waterColumnAt(p, c);
    return c.loaded ? 0.0 : -1.0;
}

float waterExit(vec3 entry, vec3 dir, float path) {
    float t = 0.1;
    float known = waterKnownAt(entry + dir * t);
    if (known < 0.0) {
        return path;
    }
    if (known < 0.5) {
        // Just past the face there's no water: the view grazes a waterfall's side (or meets a face from behind),
        // through barely any water. (Taken the whole way, a waterfall's side edges were dark blue lines.)
        return min(path, 0.1);
    }
    // On through the water: the light volume's blocks while the view is in it, then the column map's. (Given
    // up where it left the volume, the whole way counted as water there: across a waterfall seen from below, a
    // band one block high where the view left the volume glowed with the scattered light of 64 blocks of water.)
    for (int i = 0; i < WATER_EXIT_STEPS; i++) {
        t += WATER_EXIT_STEP;
        if (t >= path) {
            return path;
        }
        known = waterKnownAt(entry + dir * t);
        if (known < 0.0) {
            return path;
        }
        if (known < 0.5) {
            return t - 0.5 * WATER_EXIT_STEP;
        }
    }
    return path;
}

WaterSurface waterSurface(vec3 faceNormal, vec3 tangent, vec3 bitangent) {
    WaterSurface s;
    vec3 face = faceNormal;
    if (dot(face, v_Position) > 0.0) {
        face = -face;
    }
    vec3 tangentNormal;
    surfaceTexel(tangentNormal, s.roughness, s.metalness);
    s.top = abs(face.y) > 0.7;
    reflectingFace = face;
    // A waterfall's sides take the maps' full tilt, as Bedrock's (its water G-buffer holds the normal map's
    // normal on every face), so their reflection breaks up on the texel grid. (At a third of it, the
    // reflection of the landscape lay over a waterfall as one sharp, blocky picture, patches that read as
    // z-fighting with what was behind it.)
    s.n = normalize(tangent * tangentNormal.x + bitangent * tangentNormal.y + face * tangentNormal.z);
    s.n = withWaves(s.n, face, v_Position);
    if (dot(s.n, v_Position) > 0.0) {
        s.n = face;
    }
    s.v = normalize(-v_Position);
    float nDotV = max(dot(s.n, s.v), 1e-4);
    s.fresnel = WATER_F0 + (1.0 - WATER_F0) * pow(1.0 - nDotV, 5.0);

    float opaque = texelFetch(u_GBufferDepth, ivec2(gl_FragCoord.xy), 0).r;
    float path = BOTTOMLESS;
    s.bottomless = opaque <= 0.0;
    if (opaque > 0.0) {
        // The bottom lies on the same view ray, this much farther along the view axis.
        float ratio = viewDistance(opaque) / max(viewDistance(gl_FragCoord.z), 1e-4);
        path = min(length(v_Position) * max(ratio - 1.0, 0.0), BOTTOMLESS);
    } else if (DistantParams.x > 0.5) {
        // Nothing of Java's under this water: near the edge of the loaded chunks the view runs on under the
        // surface past them, to Distant Horizons' ground. Counted as bottomless, that water came out deep
        // blue: a wall hanging under the chunk border, in front of DH's water.
        vec4 clip = u_ProjectionMatrix * u_ModelViewMatrix * vec4(v_Position, 1.0);
        float ground = distantDistanceAt(gl_FragCoord.xy / vec2(textureSize(u_GBufferDepth, 0)), clip.xy / clip.w);
        if (ground > 0.0) {
            s.bottomless = false;
            path = min(max(ground - length(v_Position), 0.0), BOTTOMLESS);
        }
    }
    // Bedrock's two terms: WaterExtinction's from the surface to the scene behind, whatever lies between (a
    // waterfall in front of a far wall absorbs all the way to it: blue, and lava behind it blue-green), and the
    // volumetric fog's water medium, extinction and in-scattered light, only between the water's front and
    // back depths (waterExit: as far as the water goes). (Both over the whole way, a cave's waterfall over a
    // lavafall came out a saturated green; both over the water alone, it vanished.)
    float waterPath = UnderwaterParams.x < 0.5 ? waterExit(v_Position, normalize(v_Position), path) : path;
    s.transmittance = exp(-(Absorption.rgb + Scattering.rgb) * path - vec3(WATER_VOLUME_EXTINCTION) * waterPath);
    s.path = waterPath;
    s.behindPath = path;
    s.scatters = UnderwaterParams.x < 0.5;
    s.beneathLit = 1.0;
    s.beneathSky = -1.0;
    // Where the water column map puts what's beneath under this water, the lighting pass already dimmed it by
    // the water above it (and the water's in-scattered light likewise) and says so, so nothing more here:
    // exactly one of them applies it. Whatever the path's length: gated on the path being under the 64-block
    // cap, long paths (looking across water far out, or down into a hollow under a ledge) skipped the lighting
    // pass's flag and got this pass's deep-water fallback on top, saturated blue.
    // The light the water scatters, judged in the middle of the water the view crosses: whether the sun
    // reaches it and the sky light over it. (Judged at what lies behind, a waterfall in front of a ledge's
    // underside went by which column each point of the underside fell in, on the block's edge: lit or in
    // shade, and the sky of the water on the ledge above or not, in a staircase patch the shape of that water.)
    // The shadow map holds nothing over caves (Sodium's cave culling): water under the terrain's surface is in
    // shade (its scattered light lit teal in a cave's pool at noon).
    vec3 scatterPoint = v_Position + normalize(v_Position) * (0.5 * waterPath);
    s.beneathLit = underTerrain(scatterPoint) ? 0.0 : surfaceFogShadow(scatterPoint);
    s.beneathSky = depthBelowWaterSurface(scatterPoint) >= 0.0 ? waterColumnSkyLightSoft(scatterPoint) : -1.0;
    // Its own flag rather than the same test here: this pass reconstructs the point from the water's geometry
    // and the lighting pass from its matrices, and with view bobbing they differ enough to disagree at a
    // block's edge. Read over Distant Horizons' ground too, which the lighting pass dims and flags the same
    // way (read only over Java's terrain, DH's ground seen through the near water was dimmed by both passes).
    float flag = texelFetch(u_LitFlags, ivec2(gl_FragCoord.xy), 0).a;
    s.flagged = flag > 0.25 && flag < 0.75;
    if (s.flagged) {
        s.transmittance = vec3(1.0);
        s.scatters = false;
    }
    if (UnderwaterParams.x > 0.5) {
        // Seen from under water (DeferredWater's underwater branch): what lies beyond is in air, and the
        // lighting pass already attenuated it along the path to this surface. Outside Snell's window
        // (1.33² (1 - cos²) > 1) the surface reflects totally.
        s.transmittance = vec3(1.0);
        float cosine = clamp(dot(s.n, s.v), 0.0, 1.0);
        if (1.7689 * (1.0 - cosine * cosine) > 1.0) {
            s.fresnel = 1.0;
        }
    }
    // OIT blends one opacity for all channels. Using the least-transmitted channel keeps the color solved
    // for below (waterColor) non-negative; the per-channel tint goes into that color.
    float leastTransmitted = min(s.transmittance.r, min(s.transmittance.g, s.transmittance.b));
    s.opacity = clamp(1.0 - (1.0 - s.fresnel) * leastTransmitted, 0.0, 1.0);
    // Seen from above, the water adds its reflection to what lies beneath in HDR and tone maps the sum (waterColor),
    // as Bedrock's deferred water does and the lighting pass does for DH's water. That needn't fit the one
    // opacity the blend allows over the scene: drawn opaque, with what lies beneath taken from the scene copies.
    // (Mixed in encoded colours, the near water's reflections came out much weaker than DH's water beside it.)
    if (UnderwaterParams.x < 0.5) {
        s.opacity = 1.0;
    }
    // The water views that leave the surface out (GBufferDebugView 3 and 4): fully see-through.
    // And the far terrain views (7 to 10), which show only what's under it.
    // And the water map view (the shadow test's DebugParams.x 3), whose codes the surface's own shading
    // covered in a mess of streaks.
    if (abs(DebugParams.w - 3.0) < 0.5 || abs(DebugParams.w - 4.0) < 0.5
            || (DebugParams.w > 6.5 && DebugParams.w < 10.5) || DebugParams.x > 2.5) {
        s.opacity = 0.0;
    }
    // The water flag view (6): see-through to the lighting pass's codes, but yellow where this pass shades
    // the water itself with nothing at all beneath it (its deep-water fallback).
    if (abs(DebugParams.w - 6.0) < 0.5) {
        s.opacity = !s.flagged && s.bottomless && UnderwaterParams.x < 0.5 ? 1.0 : 0.0;
    }
    // The reflection views (11 to 13): the reflection alone, opaque.
    if (DebugParams.w > 10.5 && DebugParams.w < 13.5 && UnderwaterParams.x < 0.5) {
        s.opacity = 1.0;
    }
    return s;
}

// Screen-space reflection: march the mirror ray through the G-buffer's depth. Returns the scene's color at the
// hit in rgb and a confidence in a (0 where the ray found nothing or left the screen).
const int SSR_STEPS = 32;
const int SSR_REFINE = 5;
const float SSR_MAX_DISTANCE = 96.0;

// Pixel position of a camera-relative point, in gl_FragCoord's orientation; z is the distance along the view
// axis.
vec3 toScreen(vec3 position, vec2 size, bool flipY) {
    vec4 clip = u_ProjectionMatrix * u_ModelViewMatrix * vec4(position, 1.0);
    vec2 pixel = (clip.xy / clip.w * 0.5 + 0.5) * size;
    if (flipY) {
        pixel.y = size.y - pixel.y;
    }
    return vec3(pixel, clip.w);
}

// Whether the framebuffer's y runs against clip space's: set in main from how this fragment's clip-space
// height changes down the screen. It was decided per pixel by which way put the fragment where it is, which on
// the screen's middle row both did: that row's reflections were looked up upside down (a line across the water).
bool screenFlipped = false;

bool onScreen(vec2 pixel, vec2 size) {
    return all(greaterThanEqual(pixel, vec2(0.0))) && all(lessThan(pixel, size));
}

// How far a reflection found at screen position hit is trusted near the screen's edges, where the scene it
// reflects runs out (the scene probe, which holds the terrain around the camera, takes over).
float screenEdgeFade(vec2 hit, vec2 size) {
    vec2 edge = min(hit, size - hit) / size;
    return smoothstep(0.0, 0.08, edge.y) * smoothstep(0.0, 0.05, edge.x);
}

// A point's screen position for the reflection marches. A mirror ray that leaves the screen misses, and the scene
// probe reflects what lies there (held to the screen's sides, it ran up the edge column: streaks).
vec3 toScreenEdge(vec3 position, vec2 size, bool flipY) {
    return toScreen(position, size, flipY);
}

bool onScreenY(vec2 pixel, vec2 size) {
    return all(greaterThanEqual(pixel, vec2(0.0))) && all(lessThan(pixel, size));
}

vec4 screenSpaceReflection(vec3 origin, vec3 direction, vec2 size, bool flipY) {
    float stepLength = 0.25;
    float travelled = 0.0;
    vec3 previous = origin;
    for (int i = 0; i < SSR_STEPS && travelled < SSR_MAX_DISTANCE; i++) {
        travelled += stepLength;
        vec3 point = origin + direction * travelled;
        vec3 screen = toScreenEdge(point, size, flipY);
        if (screen.z <= 0.0 || !onScreenY(screen.xy, size)) {
            return vec4(0.0);
        }
        float depth = texelFetch(u_GBufferDepth, ivec2(screen.xy), 0).r;
        if (depth > 0.0 && screen.z > viewDistance(depth)) {
            // Behind the depth buffer: the crossing is refined between the last step in front and this one, and
            // is a hit if the refined point lies on the surface; else the ray passed behind a thin object and
            // goes on. (Given up at the first object it passed behind, the reflections of what lay beyond it
            // were cut off: the sky showed instead.)
            vec3 front = previous;
            vec3 back = point;
            for (int j = 0; j < SSR_REFINE; j++) {
                vec3 middle = (front + back) * 0.5;
                vec3 m = toScreenEdge(middle, size, flipY);
                float d = onScreenY(m.xy, size) ? texelFetch(u_GBufferDepth, ivec2(m.xy), 0).r : 0.0;
                if (d > 0.0 && m.z > viewDistance(d)) {
                    back = middle;
                } else {
                    front = middle;
                }
            }
            vec3 b = toScreenEdge(back, size, flipY);
            float bDepth = onScreenY(b.xy, size) ? texelFetch(u_GBufferDepth, ivec2(b.xy), 0).r : 0.0;
            if (bDepth > 0.0 && b.z - viewDistance(bDepth) < max(length(back - front) * 4.0, 0.5)
                    && dot(back * (viewDistance(bDepth) / max(b.z, 1e-4)) - origin, reflectingFace) > -0.1) {
                vec2 hit = clamp(b.xy, vec2(0.0), size - 1.0);
                // Fade towards the screen's edges, where the reflected scene runs out.
                return vec4(texelFetch(u_LitFlags, ivec2(hit), 0).rgb, screenEdgeFade(hit, size));
            }
        }
        previous = point;
        stepLength *= 1.18;
    }
    return vec4(0.0);
}

// Distance to Distant Horizons' terrain: its depth read at texture position uv (the G-buffer's orientation),
// unprojected at the clip position ndcXy (which runs the other way vertically when the framebuffer is
// flipped: unprojecting at the texture position mirrored the far terrain, and the reflections found sky
// where they should have found the far shore). -1 where DH drew nothing.
float distantDistanceAt(vec2 uv, vec2 ndcXy) {
    float d = texture(DistantDepth, uv).r;
    bool cleared = DistantParams.y > 0.5 ? d <= 0.0 : d >= 1.0;
    if (cleared) {
        return -1.0;
    }
    float z = DistantParams.z > 0.5 ? d : d * 2.0 - 1.0;
    vec4 view = DistantInverseProjection * vec4(ndcXy, z, 1.0);
    return length(view.xyz / view.w);
}

// Where the near march found nothing: the mirror ray on out against Java's depth and Distant Horizons' (whose
// terrain the lighting pass lit into the scene copy), in steps that grow with the distance, so water near the
// edge of the render distance reflects the far shore rather than the sky behind it.
const int DISTANT_SSR_STEPS = 40;
bool distantSceneAt(vec3 p, vec2 size, bool flipY, out float sceneDistance, out float rayDistance, out ivec2 pixel);

vec4 distantReflection(vec3 origin, vec3 direction, vec2 size, bool flipY) {
    if (DistantParams.x < 0.5) {
        return vec4(0.0);
    }
    float stepLength = max(length(origin) * 0.01, 1.0);
    float travelled = 0.0;
    vec3 previous = origin;
    for (int i = 0; i < DISTANT_SSR_STEPS; i++) {
        travelled += stepLength;
        stepLength *= 1.15;
        vec3 point = origin + direction * travelled;
        vec3 screen = toScreenEdge(point, size, flipY);
        if (screen.z <= 0.0 || !onScreenY(screen.xy, size)) {
            return vec4(0.0);
        }
        ivec2 pixel = ivec2(screen.xy);
        float depth = texelFetch(u_GBufferDepth, pixel, 0).r;
        float sceneDistance;
        float rayDistance;
        if (depth > 0.0) {
            sceneDistance = viewDistance(depth);
            rayDistance = screen.z;
        } else {
            vec2 uv = (vec2(pixel) + 0.5) / size;
            vec2 ndcXy = vec2(uv.x, flipY ? 1.0 - uv.y : uv.y) * 2.0 - 1.0;
            sceneDistance = distantDistanceAt(uv, ndcXy);
            rayDistance = length(point);
        }
        if (sceneDistance < 0.0 || rayDistance <= sceneDistance) {
            previous = point;
            continue;
        }
        // Behind the scene: the crossing is refined between the last step in front and this one, and is a hit if
        // the refined point lies on the surface; else the ray passed behind something and goes on. (Taken only
        // within two steps of the surface, rays grazing up a far mountain's face, whose steps there are tens of
        // blocks long, jumped past it and found the sky: its reflection was cut off.)
        vec3 front = previous;
        vec3 back = point;
        for (int j = 0; j < 6; j++) {
            vec3 middle = (front + back) * 0.5;
            float sceneHere;
            float rayHere;
            ivec2 at;
            if (distantSceneAt(middle, size, flipY, sceneHere, rayHere, at) && rayHere > sceneHere) {
                back = middle;
            } else {
                front = middle;
            }
        }
        float sceneBack;
        float rayBack;
        ivec2 hitPixel;
        if (distantSceneAt(back, size, flipY, sceneBack, rayBack, hitPixel)
                && rayBack - sceneBack < max(length(back - front) * 4.0, 1.0)
                && dot(back * (sceneBack / max(rayBack, 1e-4)) - origin, reflectingFace) > -0.1) {
            return vec4(texelFetch(u_LitFlags, hitPixel, 0).rgb, screenEdgeFade(vec2(hitPixel), size));
        }
        previous = point;
    }
    return vec4(0.0);
}

// The scene's distance at camera-relative point p's pixel, and p's own in the same terms (along the view axis
// against Java's depth, from the camera against DH's); false off the screen or where neither drew anything.
bool distantSceneAt(vec3 p, vec2 size, bool flipY, out float sceneDistance, out float rayDistance, out ivec2 pixel) {
    vec3 screen = toScreenEdge(p, size, flipY);
    pixel = ivec2(screen.xy);
    sceneDistance = -1.0;
    rayDistance = 0.0;
    if (screen.z <= 0.0 || !onScreenY(screen.xy, size)) {
        return false;
    }
    float depth = texelFetch(u_GBufferDepth, pixel, 0).r;
    if (depth > 0.0) {
        sceneDistance = viewDistance(depth);
        rayDistance = screen.z;
    } else {
        vec2 uv = (vec2(pixel) + 0.5) / size;
        vec2 ndcXy = vec2(uv.x, flipY ? 1.0 - uv.y : uv.y) * 2.0 - 1.0;
        sceneDistance = distantDistanceAt(uv, ndcXy);
        rayDistance = length(p);
    }
    return sceneDistance >= 0.0;
}

// Bedrock's volumetric fog in front of the surface (DeferredWater applies the scattering volume on top: in-scatter
// times its alpha plus transmittance times its colour). The lighting pass's march (lighting/deferred.fsh,
// volumetricFog), in fewer steps: from above water the path to the surface is all air.
const int SURFACE_FOG_STEPS = 16;

float surfaceFogShadow(vec3 p) {
    if (ShadowParams.x < 0.5) {
        return 1.0;
    }
    vec4 clip = ShadowViewProjection[3] * vec4(p, 1.0);
    vec2 uv = clip.xy * 0.5 + 0.5;
    if (any(lessThan(uv, vec2(0.0))) || any(greaterThan(uv, vec2(1.0))) || clip.z <= 0.0 || clip.z >= 1.0) {
        return 1.0;
    }
    return clip.z >= texture(u_ShadowMap3, uv).r - ShadowCascadeBias[3] ? 1.0 : 0.0;
}

float surfaceFogCloudShadow(vec3 p, vec3 towardsLight) {
    if (CloudShadowField.w <= 0.0 || towardsLight.y <= 0.01) {
        return 1.0;
    }
    float rise = CloudShadowField.z - p.y;
    if (rise <= 0.0) {
        return 1.0;
    }
    vec2 field = (CloudShadowField.xy + p.xz + towardsLight.xz * (rise / towardsLight.y)) / CloudShadowSize.z;
    float filled = texture(u_CloudShadowMap, (floor(field) + 0.5) / CloudShadowSize.xy).r;
    return filled > 0.5 ? 1.0 - CloudShadowField.w : 1.0;
}

// rgb: in-scattered light (before exposure); transmittance in the out parameter.
vec3 surfaceFog(vec3 dir, float distance, out vec3 transmittance) {
    transmittance = vec3(1.0);
    if (AtmosphereZenith.w < 0.5 || VolumeHeight.w < 0.5) {
        return vec3(0.0);
    }
    float stepLength = min(distance, 250.0) / float(SURFACE_FOG_STEPS);
    float jitter = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
    bool moonCasts = ShadowParams.w > 0.5;
    vec3 l = normalize(moonCasts ? MoonDirection.xyz : SunDirection.xyz);
    vec3 light = moonCasts ? moonLight() : sunLight();
    float g = VolumeHeight.z;
    float cosine = dot(l, -dir);
    float phase = (1.0 - g * g) * 0.07957747 / pow(max(1.0 + g * (2.0 * cosine + g), 1e-4), 1.5);
    vec3 ambient = SkyColor.rgb * VolumeCamera.x * 0.07957747;
    vec3 inScattered = vec3(0.0);
    for (int i = 0; i < SURFACE_FOG_STEPS; i++) {
        float t = (float(i) + jitter) * stepLength;
        vec3 p = dir * t;
        float density = clamp(VolumeHeight.x * p.y + VolumeHeight.y, 0.0, 1.0);
        vec3 extinction = vec3(max(VolumeAir.w * density, 1e-6));
        vec3 scattering = extinction * VolumeAir.rgb * (1.0 - bedrockFogAmount(t));
        // No sun in a cave's air, whose roof the shadow map can't see.
        float visibility = underTerrain(p) ? 0.0 : surfaceFogShadow(p) * surfaceFogCloudShadow(p, l);
        vec3 source = scattering * (ambient + light * phase * visibility);
        vec3 stepTransmittance = exp(-extinction * stepLength);
        inScattered += transmittance * source * (1.0 - stepTransmittance) / extinction;
        transmittance *= stepTransmittance;
    }
    return inScattered;
}

// The straight-alpha color that, blended over the scene beneath at the surface's opacity, gives the water's
// look: reflection + glint + (1 - F) * (bottom * transmittance + scattered light). The parts combine on screen
// (after tone mapping), since the scene beneath and the reflections come from the finished image.
// The HDR colour (before local exposure) the picture shows as display at this fragment: toDisplay and local
// exposure inverted by refinement from guess, a channel at a time (the display goes about as the HDR's power
// 1/2.2 in their toe, so the HDR is scaled by the shortfall's 2.2nd power each step). Grading and the tone map
// rise with each channel, so it settles; a channel the display clips at 1 can't be told apart above that.
vec3 hdrOfDisplay(vec3 display, vec3 guess) {
    vec3 hdr = max(guess, vec3(1e-4));
    for (int i = 0; i < 6; i++) {
        vec3 shown = toDisplay(locallyExposed(hdr));
        hdr *= pow(clamp((display + 1e-3) / (shown + 1e-3), vec3(1.0 / 16.0), vec3(16.0)), vec3(2.2));
    }
    return hdr;
}

vec3 waterColor(WaterSurface s, float albedo) {
    if (UnderwaterParams.x > 0.5) {
        vec2 size = vec2(textureSize(u_GBufferDepth, 0));
        bool flipY = screenFlipped;
        vec3 behind = texelFetch(u_SceneColor, ivec2(gl_FragCoord.xy), 0).rgb;
        // The reflection is of the water below: screen-space where the mirror ray finds it, else what Bedrock's
        // indirect specular falls back to, the sky probe in the mirror direction. Under water that probe is the
        // underwater atmosphere (SkyAtmosphere.underwater), so the totally reflecting surface outside Snell's
        // window shows the teal of the water, not black. Faded in by sky light at IBLParameters.z 0.5, as
        // above water.
        vec3 mirror = reflect(-s.v, s.n);
        vec4 traced = screenSpaceReflection(v_Position + s.n * 0.02, mirror, size, flipY);
        vec3 toSurface = exp(-UnderwaterMedium.rgb * length(v_Position));
        vec3 probe = vec3(0.0);
        if (AtmosphereZenith.w > 0.5) {
            float skyLevel = clamp((v_LightCoord.y * 256.0 - 8.0) / 240.0, 0.0, 1.0);
            float iblFade = pow(clamp((skyLevel * 15.0 - 12.0) / 3.0, 0.0, 1.0), 3.0) * 0.5;
            probe = toDisplay(locallyExposed(bedrockSkyReflection(mirror, s.roughness, normalize(SunDirection.xyz),
                    normalize(MoonDirection.xyz)) * iblFade));
        }
        vec3 reflection = mix(probe, toDisplay(locallyExposed(traced.rgb)) * toSurface, traced.a);
        vec3 target = clamp(s.fresnel * reflection + (1.0 - s.fresnel) * behind, 0.0, 1.0);
        return clamp((target - (1.0 - s.opacity) * behind) / max(s.opacity, 1e-3), 0.0, 1.0);
    }
    vec2 levels = clamp((v_LightCoord * 256.0 - 8.0) / 240.0, 0.0, 1.0);
    float sky = levels.y * levels.y;
    // Bedrock draws the water surface into its G-buffer (DoWaterSurfaceBuffer) and DeferredIndirectSpecular
    // reflects onto it as onto terrain: the sky probe faded in over sky light 12 to 15 (cubed) at
    // IBLParameters.z 0.5, replaced by SSR where that hits, all times F0 × A + B from the BRDF table, with
    // F0 = mix(0.04, albedo, metalness) for the grey water texel. DeferredWater's own Fresnel (F0 0.02) only
    // sets how much of the scene beneath shows through.
    // The surface's sky light is the air's over it, as Bedrock's surface G-buffer holds it: the water column map's
    // (the sky light above the column's water). Java's lightmap at the water's top face comes in under 15 on
    // open water (the water blocks' own 14 smoothed in), so the fade dimmed the open lake's sky reflection;
    // within the light volume's reach the mirror ray below restored it: a brighter square round the player,
    // gone once the camera rose more than the volume's 23 blocks above the water.
    float surfaceSkyLevel = levels.y;
    if (UnderwaterParams.x < 0.5 && s.top) {
        float columnSky = waterColumnSkyLight(waterTestPoint(v_Position));
        if (columnSky >= 0.0) {
            surfaceSkyLevel = max(surfaceSkyLevel, columnSky);
        }
    }
    float iblFade = pow(clamp((surfaceSkyLevel * 15.0 - 12.0) / 3.0, 0.0, 1.0), 3.0) * 0.5;
    // Sky light only says how much of the sky the water sees as a whole: under a build floating high over a
    // lake (sky light 12 to 13) Bedrock's fade put out the reflection in the build's shape, though the mirror
    // looked out at open sky above the far hills (the dark patch looked the same in Bedrock). Where the mirror
    // ray walks the blocks around the camera (LightVolume) to open air, the sky is in the mirror: its full
    // reflection. Where it meets a block, or leaves the volume under the terrain (a cave), the fade stands. The
    // ray goes by the ripples halved, so the mirror doesn't flicker between hit and miss with every wave.
    if (UnderwaterParams.x < 0.5 && s.top && iblFade < 0.5) {
        vec3 calm = reflect(-s.v, normalize(mix(s.n, vec3(0.0, 1.0, 0.0), 0.5)));
        calm.y = max(calm.y, 0.02);
        vec3 from = v_Position + vec3(0.0, 0.1, 0.0);
        if (inLightVolume(from)) {
            iblFade = max(iblFade, 0.5 * voxelRayVisibility(from, normalize(calm), 96));
        } else if (surfaceSkyLevel > 0.0) {
            // Past the volume, no blocks to walk: the sky light says how far the open sky lies, about a level a
            // block in from a cover's edge, and the mirror ray, rising at its angle, reaches that far before it
            // has climbed to the cover if the cover is at least COVER_HEIGHT blocks up. (The fade stood alone
            // there: the water under a floating platform, its reflection put out in the platform's shape, black
            // from afar until the camera came within the volume's reach.) Where no sky light reaches (a cave) it
            // stands. (The terrain's top doesn't tell a cave: under a platform's middle it can lie at the
            // platform.)
            const float COVER_HEIGHT = 4.0;
            float toOpenSky = max(15.0 - surfaceSkyLevel * 15.0, 0.0);
            float climb = toOpenSky * calm.y / max(length(calm.xz), 1e-3);
            iblFade = max(iblFade, 0.5 * (1.0 - smoothstep(COVER_HEIGHT, 2.0 * COVER_HEIGHT, climb)));
        }
    }
    float f0 = mix(0.04, albedo, s.metalness);
    float nDotVClamped = clamp(dot(s.n, s.v), 0.0, 1.0);
    float specularScale;
    if (Animation.z > 0.5) {
        vec2 ab = texture(u_BrdfLut, vec2(nDotVClamped, 1.0 - s.roughness)).rg;
        specularScale = f0 * ab.x + ab.y;
    } else {
        specularScale = (f0 + (max(1.0 - s.roughness, f0) - f0) * pow(1.0 - nDotVClamped, 5.0))
                * (1.0 - 0.7 * s.roughness);
    }
    vec3 sunDir = normalize(SunDirection.xyz);
    vec3 moonDir = normalize(MoonDirection.xyz);
    vec2 size = vec2(textureSize(u_GBufferDepth, 0));
    // Which way the framebuffer's y runs relative to clip space (screenFlipped, set in main).
    bool flipY = screenFlipped;

    // Reflection: the lighting pass's HDR scene where the mirror ray lands, else the sky (with the same horizon
    // handling as the deferred pass's reflections).
    vec3 mirror = reflect(-s.v, s.n);
    // Seen at a low angle, a ripple can tilt the mirror ray below the water's plane, where it can only find the
    // sky; DH's flat water beside it always reflects upwards and found the far shore (a seam between them).
    // Kept a little above the plane.
    if (UnderwaterParams.x < 0.5 && s.top && mirror.y < 0.02) {
        mirror = normalize(vec3(mirror.x, 0.02 + 0.5 * abs(mirror.y), mirror.z));
    }
    // The reflection, what lies beneath and the surface's fog are added in HDR (this renderer's units, before
    // exposure) and exposed, locally exposed and tone mapped once, as the lighting pass does for DH's water and
    // Bedrock's deferred water does: the marches read the lighting pass's HDR scene (u_LitFlags), not the
    // finished picture. (Scaled after the tone map, the near water's reflections of terrain differed from the
    // far water's beside it.)
    vec3 skyReflection;
    if (AtmosphereZenith.w > 0.5) {
        // Bedrock's sky probe is its sky (the atmosphere function), so the water reflects the same sky.
        // Where the screen's march would have found the terrain on the screen, its sky alone (sky.glsl).
        skyReflection = bedrockSkyReflectionFrom(v_Position, mirror, s.roughness, sunDir, moonDir) * iblFade;
    } else {
        float horizonShare = 0.3 * (1.0 - clamp(mirror.y * 0.5 + 0.5, 0.0, 1.0));
        skyReflection = mix(SkyColor.rgb, SkyHorizonColor.rgb, horizonShare) * iblFade;
        // Rougher texels see a blurrier sky; here the reflected sky leans towards its average.
        skyReflection = mix(skyReflection, mix(SkyColor.rgb, SkyHorizonColor.rgb, 0.15) * iblFade, s.roughness);
    }
    // Bedrock's SSR is mirror-only: full up to roughness 0.3, gone by 0.4.
    // Off with the preset's SSR (low reflections): the probe alone.
    float ssrWeight = (1.0 - smoothstep(0.3, 0.4, s.roughness)) * step(0.5, SkyProbeParams.z);
    // Bedrock's reflection passes' result for this pixel (ReflectionPass: the march, the gap fill and the
    // resolve accumulated over frames), premultiplied; where they found no water here, this fragment's own march.
    vec4 resolved = texture(u_Reflections, gl_FragCoord.xy / vec2(textureSize(u_GBufferDepth, 0)));
    vec4 traced;
    float nearHit;
    float farHit = 0.0;
    vec3 reflection;
    // Only on the faces that look up: the reflection pass marches from the water surface over each pixel, the
    // top of the column (still water's ripples, a mirror that looks up). A waterfall's side took the reflection
    // of the pool's surface behind or below it, rippling in place across the falling ripples.
    if (resolved.w > -1.5 && s.top) {
        // The resolve holds the hits' confidence (Bedrock's fades, averaged over recent frames: ripples flip rays
        // between hit and miss) with their reflection premultiplied by it, and Bedrock mixes the probe and the
        // screen's reflection by it as it is (SSR.a x SSRParameters.y, 1). (Sharpened, as it was while the scene
        // probe captured nothing, it squeezed Bedrock's wide fades into a thin band at the screen's edges.)
        float confidence = clamp(resolved.w, 0.0, 1.0);
        vec3 hitColor = confidence > 1e-3 ? resolved.rgb / confidence : vec3(0.0);
        float hitWeight = confidence;
        traced = vec4(hitColor * hitWeight, hitWeight);
        nearHit = hitWeight;
        reflection = mix(skyReflection, hitColor, hitWeight * ssrWeight);
    } else {
        traced = ssrWeight > 0.0 ? screenSpaceReflection(v_Position + s.n * 0.02, mirror, size, flipY) : vec4(0.0);
        nearHit = traced.a;
        if (ssrWeight > 0.0 && traced.a < 0.5) {
            vec4 far = distantReflection(v_Position + s.n * 0.02, mirror, size, flipY);
            if (far.a > traced.a) {
                traced = far;
                farHit = far.a;
            }
        }
        reflection = mix(skyReflection, traced.rgb, traced.a * ssrWeight);
        traced.rgb *= traced.a;
    }
    // The reflection views (the flicker test's): 11 where each reflection comes from (red: the screen-space
    // march's hit, green: the far march's against Distant Horizons' depth, blue: the sky's share), 12 the
    // reflected sky alone, 13 the reflected scene alone. Drawn opaque (waterSurface).
    int reflectionView = int(DebugParams.w + 0.5);
    if (reflectionView == 11) {
        return vec3(nearHit * ssrWeight, farHit * ssrWeight, 0.15 + 0.85 * (1.0 - traced.a * ssrWeight));
    } else if (reflectionView == 12) {
        return toDisplay(locallyExposed(skyReflection));
    } else if (reflectionView == 13) {
        return toDisplay(locallyExposed(traced.rgb * ssrWeight));
    }

    // Sun glint.
    float nDotL = max(dot(s.n, sunDir), 0.0);
    vec3 glint = vec3(0.0);
    // No glint on water under the terrain's surface (a cave's pool glinted in the noon sun: an orange blob).
    if (nDotL > 0.0 && !underTerrain(v_Position + vec3(0.0, 0.1, 0.0))) {
        float nDotV = max(dot(s.n, s.v), 1e-4);
        vec3 h = normalize(sunDir + s.v);
        float fresnel = WATER_F0 + (1.0 - WATER_F0) * pow(1.0 - max(dot(h, s.v), 0.0), 5.0);
        float r = max(s.roughness, 0.05);  // Bedrock's floor
        float geometry = smithG1(nDotV, r) * smithG1(nDotL, r);
        glint = sunLight() * fresnel * ggx(max(dot(s.n, h), 0.0), r) * geometry / (4.0 * nDotV) * sky;
    }

    vec3 behind = texelFetch(u_SceneColor, ivec2(gl_FragCoord.xy), 0).rgb;
    // What lies beneath, from the lighting pass's HDR scene. Java draws entities and particles over that pass's
    // picture (and bloom adds to it), which its HDR scene doesn't hold. Where they cover it, what's beneath is
    // their HDR colour, recovered from the picture (hdrOfDisplay). (Their difference from the terrain behind them
    // added after the tone map, dimmed by the water, didn't cancel that terrain under the tone map's curve: the
    // wall behind a cow showed through it, as if the cow were half transparent.) Small differences (bloom) are
    // still added after the tone map.
    vec3 beneath = texelFetch(u_LitFlags, ivec2(gl_FragCoord.xy), 0).rgb;
    vec3 drawnOver = behind - toDisplay(locallyExposed(beneath));
    if (max(abs(drawnOver.r), max(abs(drawnOver.g), abs(drawnOver.b))) > 6.0 / 255.0) {
        beneath = hdrOfDisplay(behind, beneath);
        drawnOver = behind - toDisplay(locallyExposed(beneath));
    }
    // Bedrock's water only absorbs (WaterExtinction); light scattered in the water comes from volumetric fog.
    vec3 transmitted = beneath * s.transmittance;
    if (s.scatters) {
        // Beyond the water column map, the water's own scattered light (the lighting pass adds it within).
        float sunVisibility = s.beneathLit;
        float skyAccess = min(VolumeCamera.x, s.beneathSky >= 0.0 ? waterSkyAccess(s.beneathSky)
                : waterSkyAccess(clamp(levels.y + 1.0 / 15.0, 0.0, 1.0)));
        // As the fog's march does (lighting/volume.fsh): in the light volume, no sun where no sky light reaches
        // the water, and where it isn't full the blocks towards the sun stand in for the shadow map's missing
        // casters (Sodium's cave culling). By the shadow map alone, a waterfall deep in a cave scattered
        // sunlight in pale blue patches wherever the map had no caster over it. The sky's share too goes by
        // the water's own sky light there, not the column's (the sea's, far above the cave).
        vec3 inWater = v_Position + normalize(v_Position) * (0.5 * s.path); // as for beneathLit
        vec2 here = lightVolumeAt(inWater);
        if (here.x >= 0.0) {
            vec3 l = normalize(ShadowParams.w > 0.5 ? MoonDirection.xyz : SunDirection.xyz);
            sunVisibility *= here.x > 0.0001 ? (here.x < 0.999 ? voxelRayVisibility(inWater, l, 24) : 1.0) : 0.0;
            skyAccess = min(skyAccess, waterSkyAccess(clamp(here.x + 1.0 / 15.0, 0.0, 1.0)) * step(0.0001, here.x));
        }
        transmitted += waterInScatter(normalize(v_Position), s.path, sunVisibility, skyAccess);
    }
    // A waterfall in front of a lake: drawn opaque over the scene copied before any water, it showed the
    // lake's bed as if the lake had no surface (no reflection, none of the lake's look beside it), and its own
    // water took nothing away there (the bed's flag), while land behind it was dimmed by all the water in
    // front: through the waterfall the lake and the shore didn't match. The lake's surface, where the view
    // crosses it behind the waterfall, is drawn here: its waves' mirror (the sky, the screen where the march
    // hits) over the bed beneath, seen through the water up to it as land is (WaterExtinction all the way, the
    // volume's own over the waterfall's water).
    if (!s.top && s.flagged && UnderwaterParams.x < 0.5) {
        vec3 dir = normalize(v_Position);
        WaterColumn lakeColumn;
        vec3 bed = v_Position + dir * s.behindPath;
        if (dir.y < -0.01 && waterColumnAt(waterTestPoint(bed), lakeColumn)) {
            float toLake = (lakeColumn.surface - WaterColumnOrigin.y - v_Position.y) / dir.y;
            if (toLake > 0.0 && toLake < s.behindPath) {
                vec3 onLake = v_Position + dir * toLake;
                vec3 lakeNormal = withWaves(vec3(0.0, 1.0, 0.0), vec3(0.0, 1.0, 0.0), onLake);
                vec3 lakeMirror = reflect(dir, lakeNormal);
                lakeMirror.y = max(lakeMirror.y, 0.02);
                lakeMirror = normalize(lakeMirror);
                float lakeFade = pow(clamp((lakeColumn.sky * 15.0 - 12.0) / 3.0, 0.0, 1.0), 3.0) * 0.5;
                if (lakeFade < 0.5 && inLightVolume(onLake + vec3(0.0, 0.1, 0.0))) {
                    lakeFade = max(lakeFade, 0.5 * voxelRayVisibility(onLake + vec3(0.0, 0.1, 0.0), lakeMirror, 96));
                }
                vec3 lakeSky = AtmosphereZenith.w > 0.5
                        ? bedrockSkyReflection(lakeMirror, s.roughness, sunDir, moonDir)
                        : mix(SkyColor.rgb, SkyHorizonColor.rgb, 0.3 * (1.0 - clamp(lakeMirror.y * 0.5 + 0.5, 0.0, 1.0)));
                // The march takes no hit behind the reflecting face's plane: here the lake's, not the
                // waterfall's (the shore behind the waterfall was refused, and the lake reflected sky there).
                vec3 fallFace = reflectingFace;
                reflectingFace = vec3(0.0, 1.0, 0.0);
                vec4 lakeHit = ssrWeight > 0.0
                        ? screenSpaceReflection(onLake + lakeNormal * 0.02, lakeMirror, size, flipY) : vec4(0.0);
                reflectingFace = fallFace;
                vec3 lakeReflection = mix(lakeSky * lakeFade, lakeHit.rgb, lakeHit.a * ssrWeight);
                float lakeCos = clamp(dot(lakeNormal, -dir), 0.0, 1.0);
                float lakeFresnel = WATER_F0 + (1.0 - WATER_F0) * pow(1.0 - lakeCos, 5.0);
                vec3 lake = lakeFresnel * lakeReflection + (1.0 - lakeFresnel) * beneath;
                float fall = min(s.path, toLake);
                vec3 throughFall = exp(-(Absorption.rgb + Scattering.rgb) * toLake
                        - vec3(WATER_VOLUME_EXTINCTION) * fall);
                float fallSky = waterSkyAccess(clamp(levels.y + 1.0 / 15.0, 0.0, 1.0));
                transmitted = lake * throughFall
                        + waterInScatter(dir, fall, s.beneathLit, min(VolumeCamera.x, fallSky));
            }
        }
    }
    vec3 surfaceLight = specularScale * reflection + glint;
    // DeferredWater fogs the surface's own light like terrain: towards the sky radiance (blended to the
    // underground colour where sky light is low) times its alpha F, by the distance fog. What shows through
    // was fogged by the lighting pass already.
    if (AtmosphereZenith.w > 0.5) {
        float fog = bedrockFogAmount(length(v_Position));
        if (fog > 0.0) {
            float open = max(sqrt(VolumeCamera.x) * 15.0 / 16.0, levels.y);
            vec3 fogColor = bedrockSkyRadiance(normalize(v_Position), sunDir, moonDir) * AtmosphereHorizon.w * open;
            surfaceLight = mix(surfaceLight, fogColor * s.fresnel, fog);
        }
        // Then the volumetric fog between the camera and the surface.
        vec3 fogTransmittance;
        vec3 fogLight = surfaceFog(normalize(v_Position), length(v_Position), fogTransmittance);
        surfaceLight = surfaceLight * fogTransmittance + fogLight * s.fresnel;
    }
    if (abs(DebugParams.w - 5.0) < 0.5) {
        transmitted = vec3(0.0); // the surface view: its reflection and glint alone
        drawnOver = vec3(0.0);
    }
    vec3 target = toDisplay(locallyExposed(surfaceLight + (1.0 - s.fresnel) * transmitted))
            + (1.0 - s.fresnel) * s.transmittance * drawnOver;
    target = clamp(target, 0.0, 1.0);
    return clamp((target - (1.0 - s.opacity) * behind) / max(s.opacity, 1e-3), 0.0, 1.0);
}

void main() {
    // Derivatives first, outside any branch: neighbouring pixels may disagree about being water.
    // Flat face normal from screen-space derivatives (turned to face the camera in waterSurface).
    vec3 dpx = dFdx(v_Position);
    vec3 dpy = dFdy(v_Position);
    // Against gl_FragCoord's own change down the screen: this backend's derivative of y can run against its
    // gl_FragCoord.y, and taken alone it turned every reflection's search upside down.
    vec4 clipHere = u_ProjectionMatrix * u_ModelViewMatrix * vec4(v_Position, 1.0);
    screenFlipped = dFdy(clipHere.y / clipHere.w) * dFdy(gl_FragCoord.y) < 0.0;
    vec3 faceNormal = normalize(cross(dpx, dpy));
    // Tangent frame from position and UV derivatives: the directions the texture's u and v run on this face.
    vec2 duvx = dFdx(v_TexCoord);
    vec2 duvy = dFdy(v_TexCoord);
    // The water sprite holds 16 texels per block: in surface-map texels, the larger of the pixel's two axes.
    surfaceFootprint = max(length(duvx), length(duvy)) / max(u_TexelSize.x, 1e-9);
    vec3 tangent = normalize(dpx * duvy.y - dpy * duvx.y + vec3(1e-9));
    vec3 bitangent = normalize(dpy * duvx.x - dpx * duvy.x + vec3(1e-9));
    vec4 color = u_UseRGSS ? sampleRGSS(u_BlockTex, v_TexCoord, u_TexelSize) : sampleNearest(u_BlockTex, v_TexCoord, u_TexelSize);

    if (isWater()) {
        // The water's side faces at the edge of the loaded chunks: Sodium closes the water off where the next
        // chunk isn't loaded, and from above those faces showed through the surface as a blue wall hanging
        // under the chunk border, in front of Distant Horizons' water (which carries on behind them). Dropped
        // in the outer two chunks while DH's terrain is lit here; a side face that far out is only ever a
        // waterfall's or one against glass, a few pixels at most.
        if (Animation.w > 0.0 && UnderwaterParams.x < 0.5 && abs(faceNormal.y) < 0.2
                && length(v_Position.xz) > Animation.w) {
            discard;
        }
        // In a chunk Sodium has just started drawing (columnHeld), the lighting pass shows DH's picture for a few
        // frames; this water gives way to it until then.
        if (DistantParams.x > 0.5 && UnderwaterParams.x < 0.5 && columnHeld(v_Position)) {
            vec4 clip = u_ProjectionMatrix * u_ModelViewMatrix * vec4(v_Position, 1.0);
            if (distantDistanceAt(gl_FragCoord.xy / vec2(textureSize(u_GBufferDepth, 0)), clip.xy / clip.w) > 0.0) {
                discard;
            }
        }
        WaterSurface surface = waterSurface(faceNormal, tangent, bitangent);
        #ifdef OIT_ALPHA_ONLY
        executeAlphaOnlyPhase(gl_FragCoord.z, surface.opacity);
        #else
        // The water texel's grey (untinted: Bedrock's G-buffer gets water_still_grey's colour), linear.
        float albedo = toLinear(vec3(dot(color.rgb, vec3(0.2126, 0.7152, 0.0722)))).r;
        vec3 shaded = abs(DebugParams.w - 6.0) < 0.5 ? vec3(0.95, 0.85, 0.0) : waterColor(surface, albedo);
        // Not through Sodium's fog (calculateFinalColor): the water's shading does Bedrock's fog itself, and
        // Sodium's blends a chunk's water towards Java's fog colour while the chunk fades in (fadeFactor) and
        // near the render distance's edge (a flash of other lighting as water chunks came in; a band before
        // DH's water).
        // (With improved transparency on, the accumulation phase still needs its colour weighted and
        // premultiplied, which calculateFinalColor did.)
        vec4 result = vec4(shaded, surface.opacity);
        #ifdef OIT_ACCUMULATE
        result = sampleColorForAccumulation(result);
        #endif
        fragColor = result;
        #endif
        return;
    }

    color *= v_Color;

#ifdef ALPHA_CUTOUT
    if (color.a < ALPHA_CUTOUT) {
        discard;
    }
#endif

    #ifdef OIT_ALPHA_ONLY
    executeAlphaOnlyPhase(gl_FragCoord.z, color.a);
    #else
    fragColor = calculateFinalColor(color);
    #endif
}
