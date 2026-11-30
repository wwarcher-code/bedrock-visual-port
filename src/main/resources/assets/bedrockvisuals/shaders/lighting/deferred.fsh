#version 330
#extension GL_ARB_separate_shader_objects : require

// Deferred lighting: turns the G-buffer into lit color. Terrain only. Within the shadow map's range the sun
// (or moon) is tested against it; beyond it, sky light stands in for sun visibility.

uniform sampler2D Albedo;
uniform sampler2D Normal;
uniform sampler2D Material;
uniform sampler2D Light;
uniform sampler2D Depth;
uniform sampler2D ShadowMap0;    // Bedrock's four shadow cascades (ShadowPass.java), nearest first
uniform sampler2D ShadowMap1;
uniform sampler2D ShadowMap2;
uniform sampler2D ShadowMap3;
uniform sampler2D CloudShadowMap;  // filled cloud cells (CloudShadows.java)
uniform sampler2D WaterColumnMap; // each column's top water body (WaterColumns.java)
uniform sampler2D CausticsMap;     // Bedrock's renderer/caustics.png: frames of 32x32 stacked vertically
uniform sampler2D BrdfLut;         // Bedrock's renderer/brdf_lut.png (BrdfLut.java)
uniform sampler2D CloudCoverage;   // the cloud cells' share per area, mipmapped (CloudShadows.java)
uniform sampler2D DistantColor;    // Distant Horizons' colour and depth this frame (DistantTerrain)
uniform sampler2D DistantDepth;      // with DistantParams.w: DH's depth before its water (the ground)
uniform sampler2D DistantWaterDepth; // DH's final depth, its water surface included
uniform sampler2D DistantFinalColor; // DH's final colour, its water included
uniform sampler2D PreviousScene;   // the previous frame's HDR scene (BloomPass.java), for reflections
uniform sampler2D RtShadowMap;     // ray-traced sun or moon visibility per pixel, red (RtShadows.java)
#include <bedrockvisuals:rt_probes.glsl>
uniform sampler2D RtEmissiveMap;   // ray-traced diffuse light over pi (RtEmissive.java), three times the width: the
                                   // light from emissive texels, the bounced light, and where the light comes from
                                   // (xyz: towards it, as long as it comes from one way)
layout(std140) uniform RtShadowData {
    vec4 RtShadowParams;           // x: RtShadowMap holds this frame's, y: show the comparison view
                                   // z: the loaded chunks' reach in chunks (beyondCasters); w: 1 leaves out
                                   // the traced light's highlight (debugging: ScriptRunner's rthighlight)
    vec4 RtEmissiveParams;         // x: RtEmissiveMap's emitted light is this frame's, y: the share of block light
                                   // kept under it, z: its bounced light is this frame's, w: and brings the
                                   // sky's light back (Bedrock's sky ambient term left out)
    vec4 RtLightGridCorner;        // xyz: the emitted light's grid's lowest corner relative to the camera; w: 1 if any
    vec4 RtLightGridSize;          // xyz: its size in blocks (EmissiveLights)
};

#include <bedrockvisuals:common.glsl>
#define SKY_PROBE SkyProbe
#define SKY_ONLY_PROBE SkyOnlyProbe
#include <bedrockvisuals:sky.glsl>
#define WATER_COLUMNS WaterColumnMap
#include <bedrockvisuals:water_columns.glsl>
layout(std140) uniform DistantData {
    mat4 DistantInverseProjection; // Distant Horizons' clip space to its view space
    vec4 DistantParams;            // x: its terrain is lit here, y: reversed depth, z: [0, 1] clip depth,
                                   // w: DistantDepth is the ground under DH's water (DistantHorizonsAdapter)
    vec4 DistantLightmap;          // rgb: Minecraft's lightmap at full sky light, which DH multiplied in;
                                   // w: the sea's surface height relative to the camera
    vec4 DistantHeightOrigin;      // xz: the camera's world x, z modulo the height map's width in blocks;
                                   // y: its height above the level's floor; w: 1 when there are heights
    vec4 FroxelParams;             // x: 1 when this frame's froxel volume is there (FroxelVolume.java)
    vec4 DistantBlockLightmap[16]; // rgb: Minecraft's lightmap at full sky light, per block light level
};
uniform sampler2D SunTexture;         // Bedrock's textures/environment/sun (SunMoon.java)
uniform sampler2D MoonTexture;        // and moon_phases: 4 across, 2 down
uniform sampler2D FroxelScatter;      // Bedrock's coarse fog grid: in-scattered light to each slice
uniform sampler2D FroxelTransmittance; // and the transmittance (froxels.glsl)
#include <bedrockvisuals:froxels.glsl>
uniform sampler2D DistantHeightMap; // the far terrain's heights (DistantHeights.java)
uniform sampler2D DistantLightMap;  // and its block light at the surface, finer and nearer (level × 17 / 255)
uniform sampler2D LightVolumeMap;   // sky and block light around the camera (LightVolume.java)
// Bedrock's point lights (PointLights.java): the blocks the packs declare as point lights near the camera.
const int MAX_POINT_LIGHTS = 64;
layout(std140) uniform PointLightData {
    vec4 PointLightCount;                    // x: how many; y: 1 when BlockLightColorMap holds colours
    vec4 PointLights[MAX_POINT_LIGHTS * 2];  // per light: camera-relative position and radius, then colour
};
#define LIGHT_VOLUME LightVolumeMap
#include <bedrockvisuals:light_volume.glsl>

// Bedrock's coloured block light (BlockLightColors.java; GPU block lighting): per block, the mixed colour of the
// pack-coloured lights reaching it (rgb) and their strongest level (a), in the light volume's layout.
uniform sampler2D BlockLightColorMap;

vec4 blockLightColorCell(ivec3 cameraCell) {
    ivec3 cell = cameraCell + ivec3(floor(LightVolumeOrigin.xyz));
    cell = ivec3(int(mod(float(cell.x), 128.0)), int(mod(float(cell.y), 48.0)), int(mod(float(cell.z), 128.0)));
    return texelFetch(BlockLightColorMap, ivec2((cell.y % 8) * 128 + cell.x, (cell.y / 8) * 128 + cell.z), 0);
}

// The block light's radiance per BlockLightColor at a surface: Minecraft's level through Bedrock's falloff colours,
// or, where the pack-coloured lights make up that level, their colour. Read as Bedrock reads its voxels: at the
// surface plus 0.2 of its normal, less half a block, blended between the blocks around it (here all eight; a block
// with no coloured light counts as none).
vec3 blockLightRadiance(float level, vec3 position, vec3 n) {
    vec3 plain = blockLightColor(level);
    if (PointLightCount.y < 0.5 || level <= 0.0) {
        return plain;
    }
    vec3 p = position + n * 0.2 - 0.5;
    if (!inLightVolume(p) || !inLightVolume(p + 1.0)) {
        return plain;
    }
    vec3 base = floor(p + fract(LightVolumeOrigin.xyz)) - fract(LightVolumeOrigin.xyz);
    vec3 f = p - base;
    ivec3 cell = ivec3(floor(p + fract(LightVolumeOrigin.xyz)));
    vec3 color = vec3(0.0);
    float coloredLevel = 0.0;
    float coverage = 0.0;
    for (int i = 0; i < 8; i++) {
        ivec3 o = ivec3(i & 1, (i >> 1) & 1, (i >> 2) & 1);
        vec3 w3 = mix(1.0 - f, f, vec3(o));
        float w = w3.x * w3.y * w3.z;
        vec4 c = blockLightColorCell(cell + o);
        if (c.a > 0.0) {
            color += c.rgb * w;
            coverage += w;
            coloredLevel += c.a * w;
        }
    }
    if (coverage <= 0.0) {
        return plain;
    }
    color /= coverage;
    // How much of the light here is the coloured lights': all of it where their level reaches Minecraft's,
    // fading out over two levels below it.
    float share = clamp(1.0 - (level - coloredLevel) * 7.5, 0.0, 1.0) * clamp(coverage * 2.0, 0.0, 1.0);
    return mix(plain, color * level * level, share);
}

#define CLOUD_CELLS CloudShadowMap
#define CLOUD_BRDF BrdfLut
#include <bedrockvisuals:cloud_lighting.glsl>


layout(location = 0) in vec2 texCoord;
layout(location = 0) out vec4 fragColor;
// Pre-exposure luminance, for the auto exposure's histogram (LuminanceMeter.java).
layout(location = 1) out vec4 meterLuminance;
// The HDR colour before exposure, for bloom (BloomPass.java); alpha 0 where Java's own sky is kept.
layout(location = 2) out vec4 hdrColor;


vec3 directLight(vec3 n, vec3 v, vec3 l, vec3 radiance, vec3 diffuseColor, vec3 f0, float roughness) {
    float nDotL = max(dot(n, l), 0.0);
    if (nDotL <= 0.0) {
        return vec3(0.0);
    }
    vec3 h = normalize(l + v);
    float nDotV = max(dot(n, v), 1e-4);
    vec3 fresnel = f0 + (1.0 - f0) * pow(1.0 - max(dot(h, v), 0.0), 5.0);
    float geometry = smithG1(nDotV, roughness) * smithG1(nDotL, roughness);
    vec3 specular = fresnel * ggx(max(dot(n, h), 0.0), roughness) * geometry / (4.0 * nDotV * nDotL);
    // A plant's normal turned towards the light can face away from the camera (light through a thin sheet):
    // diffuse only there, as the specular term's 1/N·V would flare.
    if (dot(n, v) <= 0.0) {
        specular = vec3(0.0);
    }
    // Bedrock's direct lighting: Lambert (albedo / π) for the diffuse part.
    return ((1.0 - fresnel) * diffuseColor / PI + specular) * radiance * nDotL;
}

// One cascade's test: 1 lit, 0 shadowed, -1 when the point is outside it. Depth is reversed in the maps: larger
// values are nearer the light, so a point is lit when nothing nearer the light was stored.
float cascadeTest(sampler2D map, int cascade, vec3 p, float slope) {
    vec4 clip = ShadowViewProjection[cascade] * vec4(p, 1.0);
    vec2 uv = clip.xy * 0.5 + 0.5;
    if (any(lessThan(uv, vec2(0.0))) || any(greaterThan(uv, vec2(1.0))) || clip.z <= 0.0 || clip.z >= 1.0) {
        return -1.0;
    }
    // One tap: with the lookup snapped to the texel grid, Bedrock's shadow edges are crisp per texel.
    // Bedrock's bias: depth bias plus tan(acos(max(N·L, NdLFloor))) times the slope bias.
    float bias = ShadowCascadeBias[cascade] + slope * ShadowCascadeSlope[cascade];
    return clip.z >= texture(map, uv).r - bias ? 1.0 : 0.0;
}

// The nearest cascade a point falls in, or -1 (for the cascade debug view).
int nearestCascade(vec3 p) {
    for (int c = 0; c < 4; c++) {
        vec4 clip = ShadowViewProjection[c] * vec4(p, 1.0);
        vec2 uv = clip.xy * 0.5 + 0.5;
        if (all(greaterThanEqual(uv, vec2(0.0))) && all(lessThanEqual(uv, vec2(1.0))) && clip.z > 0.0 && clip.z < 1.0) {
            return c;
        }
    }
    return -1;
}

// Bedrock's cascaded shadow test: the minimum over every cascade the point falls in, or -1 outside them all.
// edgeFade is 1 inside the range and falls to 0 over its last min(range × 0.1, 8) blocks, where Bedrock fades
// shadows out.
float shadowVisibility(vec3 position, vec3 n, vec3 towardsLight, out float edgeFade) {
    edgeFade = 0.0;
    if (ShadowParams.x < 0.5) {
        return -1.0;
    }
    // Bedrock's normal offset: out along the normal by normal_offset_strength x (1 - N.L) blocks.
    float grazing = clamp(1.0 - dot(n, towardsLight), 0.0, 1.0);
    vec3 p = position + n * ShadowParams.z * grazing;
    // NdLFloor 0.04 (captured) caps the slope term at tan(acos(0.04)), about 25.
    float nDotL = max(dot(n, towardsLight), 0.04);
    float slope = sqrt(1.0 - nDotL * nDotL) / nDotL;
    float visibility = 2.0;
    float t;
    t = cascadeTest(ShadowMap0, 0, p, slope); if (t >= 0.0) visibility = min(visibility, t);
    t = cascadeTest(ShadowMap1, 1, p, slope); if (t >= 0.0) visibility = min(visibility, t);
    t = cascadeTest(ShadowMap2, 2, p, slope); if (t >= 0.0) visibility = min(visibility, t);
    t = cascadeTest(ShadowMap3, 3, p, slope); if (t >= 0.0) visibility = min(visibility, t);
    if (visibility > 1.5) {
        return -1.0;
    }
    const float RANGE = 128.0;
    float fade = min(RANGE * 0.1, 8.0);
    edgeFade = 1.0 - smoothstep(RANGE - fade, RANGE, length(position.xz));
    return visibility;
}

// How much of the light the clouds let through at this point: the point is projected along the light onto the
// middle of the cloud layer; under a filled cell it keeps 1 - cloud_shadow_contribution of the light.
float cloudShadow(vec3 position, vec3 towardsLight) {
    if (CloudShadowField.w <= 0.0 || towardsLight.y <= 0.01) {
        return 1.0;
    }
    float rise = CloudShadowField.z - position.y;
    if (rise <= 0.0) {
        return 1.0; // above the clouds
    }
    vec2 onLayer = position.xz + towardsLight.xz * (rise / towardsLight.y);
    vec2 field = (CloudShadowField.xy + onLayer) / CloudShadowSize.z;
    float filled = texture(CloudShadowMap, (floor(field) + 0.5) / CloudShadowSize.xy).r;
    // Bedrock: a shadowed point keeps at least 1 - contribution of the light.
    return filled > 0.5 ? 1.0 - CloudShadowField.w : 1.0;
}

// Bedrock's volumetric fog (PopulateVolume + VolumeScattering), marched along the view instead of through a
// froxel grid: per step, the medium (water below the surface while the camera is under water, else air with
// its height density), in-scattered sky ambient (1/4π) and sun or moon light through the shadow map and the
// cloud shadows (Henyey-Greenstein), integrated front to back. Out to 250 blocks (volumetric_fog
// far_plane), and faded out where the distance fog takes over, as Bedrock does.
const int VOLUME_STEPS = 48;
const float VOLUME_FAR = 250.0;

// Whether the camera-relative point p is in the top water body of its column (WaterColumns.java). It stands
// in for Bedrock's water front and back depths with the camera above water.
bool inWaterColumn(vec3 p) {
    return depthBelowWaterSurface(p) >= 0.0;
}

float phaseHG(float g, float cosine) {
    return (1.0 - g * g) * 0.07957747 / pow(max(1.0 + g * (2.0 * cosine + g), 1e-4), 1.5);
}

// The far terrain's shadow at p towards the light (DistantHeights.java): marched across the height map of
// Distant Horizons' terrain (a cell of 8 blocks, the top of its highest solid block and, in g, the bottom of
// the solid run it's part of where that's open beneath: before, a floating build shaded everything under it,
// straight down whatever the sun's angle, past the cascades' reach), in steps that grow with
// the distance. Where the shadow cascades cover p, only casters beyond their reach count (they hold the near
// ones, in full detail). Soft over a few blocks, wider farther out, as the map is coarse.
const int HEIGHT_STEPS = 64;
const float HEIGHT_CELL = 8.0;
const float HEIGHT_SIZE = 1024.0;
// Where the shadow test covering a point's ray stops seeing casters, and the far terrain's heights take over.
// The cascades reach 120 blocks. Ray-traced shadows see every loaded chunk: only outside them (by chunk, from
// the camera's) do the heights count. At 120 blocks they shaded the loaded terrain past it, already traced,
// by 8-block cells' tops (a tree's crown over its whole cell): dark blotches over chunks that had just come in,
// which went away as the camera came within 120 blocks of them.
bool beyondCasters(vec3 q) {
    if (RtShadowParams.x > 0.5 && RtShadowParams.z > 0.5) {
        vec2 chunk = floor((q.xz + mod(DistantHeightOrigin.xz, 16.0)) / 16.0);
        return max(abs(chunk.x), abs(chunk.y)) > RtShadowParams.z;
    }
    return dot(q.xz, q.xz) > 120.0 * 120.0;
}

// The far terrain's block light (0 to 15) at camera-relative p, between its four nearest cells, from
// DistantHeights' light map (2-block cells out to 960 blocks, faded out from 830); 0 where it has none.
const float LIGHT_CELL = 2.0;
const float LIGHT_SIZE = 1024.0;
float distantBlockLight(vec3 p) {
    float reach = max(abs(p.x), abs(p.z));
    if (DistantHeightOrigin.w < 0.5 || reach > 896.0) {
        return 0.0;
    }
    vec2 c = (p.xz + mod(DistantHeightOrigin.xz, LIGHT_CELL * LIGHT_SIZE)) / LIGHT_CELL - 0.5;
    vec2 base = floor(c);
    vec2 f = c - base;
    float a = texelFetch(DistantLightMap, ivec2(mod(base, LIGHT_SIZE)), 0).r;
    float b = texelFetch(DistantLightMap, ivec2(mod(base + vec2(1.0, 0.0), LIGHT_SIZE)), 0).r;
    float d = texelFetch(DistantLightMap, ivec2(mod(base + vec2(0.0, 1.0), LIGHT_SIZE)), 0).r;
    float e = texelFetch(DistantLightMap, ivec2(mod(base + vec2(1.0), LIGHT_SIZE)), 0).r;
    float level = mix(mix(a, b, f.x), mix(d, e, f.x), f.y) * 15.0;
    return level * (1.0 - smoothstep(832.0, 896.0, reach));
}

// Minecraft's lightmap at full sky light and block light level (0 to 15, between levels): what Distant
// Horizons multiplied its colour by there.
vec3 distantLightmapAt(float level) {
    int below = int(floor(clamp(level, 0.0, 15.0)));
    int above = min(below + 1, 15);
    return mix(DistantBlockLightmap[below].rgb, DistantBlockLightmap[above].rgb, clamp(level, 0.0, 15.0) - float(below));
}

float distantHeightShadow(vec3 p, vec3 towardsLight, bool cascadeCovered) {
    if (DistantHeightOrigin.w < 0.5 || towardsLight.y < 0.01) {
        return 1.0;
    }
    float visibility = 1.0;
    float t = 1.5 * HEIGHT_CELL;
    for (int i = 0; i < HEIGHT_STEPS; i++) {
        vec3 q = p + towardsLight * t;
        float above = q.y + DistantHeightOrigin.y;
        if (above > 448.0) {
            break; // above any terrain
        }
        if (!cascadeCovered || beyondCasters(q)) {
            ivec2 texel = ivec2(mod(floor((q.xz + DistantHeightOrigin.xz) / HEIGHT_CELL), HEIGHT_SIZE));
            vec2 run = texelFetch(DistantHeightMap, texel, 0).rg * 65535.0;
            float height = run.x;
            if (height > 0.0) {
                float under = height - above;
                if (run.y > 0.0) {
                    // Open beneath the run (a floating build, an overhang): only the run itself shades.
                    under = min(under, above - run.y);
                }
                visibility = min(visibility, 1.0 - clamp(under / max(t * 0.02, 2.0), 0.0, 1.0));
                if (visibility <= 0.0) {
                    return 0.0;
                }
            }
        }
        t += max(HEIGHT_CELL, t * 0.08);
    }
    return visibility;
}

float volumeShadow(vec3 p, vec3 towardsLight) {
    if (ShadowParams.x < 0.5) {
        return 1.0;
    }
    // The outer cascade: the fog reaches past the inner ones.
    float t = cascadeTest(ShadowMap3, 3, p, 0.0);
    return t < 0.0 ? 1.0 : t;
}

// rgb: in-scattered light (this renderer's units, before exposure); transmittance in the out parameter.
vec3 volumetricFog(vec3 dir, float distance, out vec3 transmittance) {
    transmittance = vec3(1.0);
    bool water = UnderwaterParams.x > 0.5;
    bool waterBelow = !water && WaterColumnOrigin.w > 0.5;
    if (AtmosphereZenith.w < 0.5 || (VolumeHeight.w < 0.5 && !water && !waterBelow)) {
        return vec3(0.0);
    }
    float end = min(distance, VOLUME_FAR);
    float stepLength = end / float(VOLUME_STEPS);
    float jitter = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
    bool moonCasts = ShadowParams.w > 0.5;
    vec3 l = normalize(moonCasts ? MoonDirection.xyz : SunDirection.xyz);
    vec3 light = moonCasts ? moonLight() : sunLight();
    float cosine = dot(l, -dir);
    vec3 ambient = SkyColor.rgb * VolumeCamera.x * 0.07957747;
    vec3 inScattered = vec3(0.0);
    for (int i = 0; i < VOLUME_STEPS; i++) {
        float t = (float(i) + jitter) * stepLength;
        vec3 p = dir * t;
        vec3 extinction;
        vec3 scattering;
        float g;
        vec3 stepAmbient = ambient;
        float stepSun = 1.0;
        if (water && p.y < UnderwaterMedium.w) {
            extinction = UnderwaterMedium.rgb;
            scattering = UnderwaterScattering.rgb;
            g = UnderwaterScattering.w;
        } else if (waterBelow && inWaterColumn(p)) {
            // Seen from above, the water between its surface and the floor scatters too (Bedrock's
            // PopulateVolume picks the water medium between the water's front and back depths), dimmed by the
            // water above it along the view at the volume's rate (waterScatterTransmittanceTo). That extinction
            // is applied per point rather than accumulated here, so shallow water seen from far doesn't depend
            // on the step length.
            extinction = vec3(0.0);
            scattering = UnderwaterScattering.rgb * waterScatterTransmittanceTo(p, dir);
            g = UnderwaterScattering.w;
            // Its ambient light by the sky light that reaches this water (Bedrock's per-froxel sky samples):
            // water under a ledge is dark, not lit by all the sky the camera sees. No sun where no sky light
            // reaches (PopulateVolume's DirectionalLightSkyLightHeuristicToggles.y test).
            float columnSky = max(waterColumnSkyLightSoft(p), 0.0);
            stepAmbient = SkyColor.rgb * waterSkyAccess(columnSky) * 0.07957747;
            // And none in water under the terrain's surface (a cave's pool), which the shadow map can't see.
            stepSun = columnSky > 0.0001 && !underTerrain(p) ? 1.0 : 0.0;
        } else {
            float density = clamp(VolumeHeight.x * p.y + VolumeHeight.y, 0.0, 1.0) * VolumeHeight.w;
            extinction = vec3(VolumeAir.w * density);
            scattering = extinction * VolumeAir.rgb;
            g = VolumeHeight.z;
            stepSun = underTerrain(p) ? 0.0 : 1.0; // no sun in a cave's air (the shadow map can't see its roof)
        }
        scattering *= 1.0 - bedrockFogAmount(t);
        float visibility = volumeShadow(p, l) * cloudShadow(p, l) * stepSun;
        vec3 source = scattering * (stepAmbient + light * phaseHG(g, cosine) * visibility);
        vec3 stepTransmittance = exp(-extinction * stepLength);
        // ∫ e^(-σt) dt over the step: (1 - e^(-σ step)) / σ, which tends to the step length as σ goes to 0
        // (the water from above, whose extinction waterTransmittanceTo applies per point instead; clamping σ
        // there made the water's in-scattered light vanish).
        vec3 stepIntegral = vec3(
                extinction.r > 1e-5 ? (1.0 - stepTransmittance.r) / extinction.r : stepLength,
                extinction.g > 1e-5 ? (1.0 - stepTransmittance.g) / extinction.g : stepLength,
                extinction.b > 1e-5 ? (1.0 - stepTransmittance.b) / extinction.b : stepLength);
        inScattered += transmittance * source * stepIntegral;
        transmittance *= stepTransmittance;
    }
    return inScattered;
}

// Where the view ray meets a square quad facing the camera towards a body of the sky (Java's sun and moon
// quads: half-size 0.3 and 0.2 at distance 1), edges along the orbit's axis; uv 0 to 1 across it, or < 0 off it.
vec2 celestialUv(vec3 ray, vec3 towards, float halfSize) {
    float facing = dot(ray, towards);
    if (facing <= 0.0) {
        return vec2(-1.0);
    }
    vec3 axis = vec3(0.0, 0.0, 1.0);
    vec3 a = normalize(axis - towards * dot(axis, towards));
    vec3 b = cross(towards, a);
    vec3 q = ray / facing;
    vec2 uv = vec2(dot(q, b), dot(q, a)) / halfSize;
    return any(greaterThan(abs(uv), vec2(1.0))) ? vec2(-1.0) : uv * 0.5 + 0.5;
}

// Bedrock's sun and moon (its SunMoon shader): the texture, linearised, times the body's colour and illuminance,
// times one plus its emissive multiplier, before exposure (SunMoon.java). Nothing where Java draws them.
vec3 celestialRadiance(vec3 ray) {
    if (SunMoonParams.x <= 0.0) {
        return vec3(0.0);
    }
    vec3 radiance = vec3(0.0);
    vec2 sunUv = celestialUv(ray, normalize(SunDirection.xyz), 0.3);
    if (sunUv.x >= 0.0) {
        vec4 texel = texture(SunTexture, sunUv);
        radiance += toLinear(texel.rgb) * texel.a * SunColor.rgb * (1.0 + SunMoonParams.z);
    }
    vec2 moonUv = celestialUv(ray, normalize(MoonDirection.xyz), 0.2);
    if (moonUv.x >= 0.0) {
        float phase = floor(SunMoonParams.y + 0.5);
        vec2 cell = vec2(mod(phase, 4.0), floor(phase / 4.0));
        vec4 texel = texture(MoonTexture, (cell + moonUv) / vec2(4.0, 2.0));
        radiance += toLinear(texel.rgb) * texel.a * MoonColor.rgb * (1.0 + SunMoonParams.w);
    }
    return radiance * SunMoonParams.x;
}

// Bedrock's water medium seen from above (PopulateVolume picks it between the water's front and back depths:
// WaterAlbedoExtinction, 0.112 a block, then DeferredWater's WaterExtinction along the view), integrated along
// this pixel's own path through the water from tIn to tOut along dir: eight steps, offset per pixel, each lit
// by the sun where the outer cascade and the clouds let it through (light shafts) and by the sky and block
// light there, as the fog grid lit it (its sky samples: the light volume, with the level per block of water
// above that Minecraft's sky light loses given back; from the water map alone, caves came out far too dark). Returns the light the water scatters towards the camera; transmittance (out) is the
// volume's 0.112 a block alone (the lighting pass applies WaterExtinction to what lies beneath itself).
vec3 waterHaze(vec3 dir, float tIn, float tOut, out vec3 transmittance) {
    float path = clamp(tOut - tIn, 0.0, 64.0);
    transmittance = exp(-vec3(WATER_VOLUME_EXTINCTION) * path);
    if (path <= 0.0) {
        return vec3(0.0);
    }
    bool moon = ShadowParams.w > 0.5;
    vec3 l = normalize(moon ? MoonDirection.xyz : SunDirection.xyz);
    vec3 light = moon ? moonLight() : sunLight();
    float phase = phaseHG(UnderwaterScattering.w, dot(l, -dir));
    vec3 sigma = waterScatterExtinction();
    const int STEPS = 8;
    float stepLength = path / float(STEPS);
    vec3 stepShare = (1.0 - exp(-sigma * stepLength)) / sigma;
    float jitter = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
    vec3 scattered = vec3(0.0);
    for (int i = 0; i < STEPS; i++) {
        vec3 p = dir * (tIn + (float(i) + jitter) * stepLength);
        WaterColumn column;
        float surfaceSky = -1.0;
        float depth = max(tIn * dir.y - p.y, 0.0);
        if (waterColumnAt(waterTestPoint(p), column)) {
            surfaceSky = max(waterColumnSkyLightSoft(waterTestPoint(p)), 0.0);
            depth = max(column.surface - WaterColumnOrigin.y - p.y, 0.0);
        }
        vec2 here = lightVolumeAt(p);
        float sky;
        if (surfaceSky >= 0.0) {
            // Minecraft's sky light drops a level in each block of water, the top one included: the water
            // blocks from this one up to the surface's are given back, whole. (Given back by the depth under
            // the surface, up to a level short, the haze inside the light volume came out darker than the
            // water map's beyond it: a square round the player that came and went as the volume's reach
            // followed the camera up and down.)
            float levelsLost = depth > 0.0 ? floor(column.surface - WaterColumnOrigin.y + LightVolumeOrigin.y - 0.01)
                    - floor(p.y + LightVolumeOrigin.y) + 1.0 : 0.0;
            sky = here.x >= 0.0 ? min(here.x + max(levelsLost, 0.0) / 15.0, max(surfaceSky, here.x)) : surfaceSky;
        } else {
            // A step in a column with no water mapped (a pillar's or a wall's, as the path runs past it): its own
            // sky light, not open water's (taken as full sky, the water beside a cave's pillars glowed blue).
            // Past the map, open water.
            bool mapped = WaterColumnOrigin.w > 0.5 && max(abs(p.x), abs(p.z)) <= WATER_COLUMN_RANGE;
            sky = here.x >= 0.0 ? here.x : mapped ? 0.0 : 1.0;
        }
        // No sun in water under the terrain's surface (a cave's pool): the shadow map holds only what Sodium
        // draws, so in a cave at noon the haze was sunlit everywhere but under the pillars' own shadows.
        float sun = sky > 0.0001 && !underTerrain(p) ? volumeShadow(p, l) * cloudShadow(p, l) : 0.0;
        vec3 source = UnderwaterScattering.rgb * ((SkyColor.rgb * waterSkyAccess(sky)
                + rtScatteredBlockLight(p, BlockLightColor.rgb * blockLightColor(max(here.y, 0.0)))) * 0.07957747
                + light * phase * sun);
        scattered += source * exp(-sigma * (float(i) * stepLength)) * stepShare;
    }
    return scattered;
}

// The volumetric fog between the camera and the camera-relative point position (along dir, distance away):
// read from Bedrock's coarse grid at this pixel and the point's view depth (FroxelVolume), else marched here.
//
// With the camera above water and the point under it (or on it: atSurface), surfaceY the water's surface
// relative to the camera: the grid gives the air down to the surface, each of the four cells around the
// pixel read where its own ray meets the surface (a cell's light is integrated along the ray through its
// centre, which far off, at a grazing angle, meets the surface tens of blocks from where the pixel's own ray
// does), and the water's own light is integrated along this pixel's path through it (waterHaze). On the grid,
// the water's haze came in cells of 8 x 8 pixels, a grid of haze however its cells were filtered.
vec3 fogTo(vec3 position, vec3 dir, float distance, float surfaceY, bool atSurface, out vec3 transmittance) {
    if (FroxelParams.x > 0.5) {
        vec3 forward = froxelForward(InverseViewProjection);
        float viewZ = dot(position, forward);
        if (surfaceY >= 0.0 || dir.y > -1e-3 || UnderwaterParams.x > 0.5) {
            return froxelFog(FroxelScatter, FroxelTransmittance, texCoord, viewZ, transmittance);
        }
        vec2 cells = vec2(FROXEL_CELLS);
        vec2 g = texCoord * cells - 0.5;
        vec2 base = floor(g);
        vec2 f = g - base;
        vec3 scattered = vec3(0.0);
        transmittance = vec3(0.0);
        for (int i = 0; i < 4; i++) {
            vec2 corner = vec2(float(i & 1), float(i >> 1));
            vec2 cellUv = (clamp(base + corner, vec2(0.0), cells - 1.0) + 0.5) / cells;
            vec2 weights = mix(1.0 - f, f, corner);
            float weight = weights.x * weights.y;
            vec4 onRay = InverseViewProjection * vec4(cellUv * 2.0 - 1.0, 0.5, 1.0);
            vec3 cellDir = normalize(onRay.xyz / onRay.w);
            float along = max(dot(cellDir, forward), 0.05);
            // Where the cell's ray meets the surface (the pixel's own crossing where it never does).
            float cellZ = (cellDir.y < -1e-3 ? surfaceY / cellDir.y : surfaceY / dir.y) * along;
            vec3 cellTransmittance;
            scattered += weight * froxelFogInAir(FroxelScatter, FroxelTransmittance, cellUv, cellZ, cellTransmittance);
            transmittance += weight * cellTransmittance;
        }
        if (!atSurface) {
            vec3 waterTransmittance;
            scattered += transmittance * waterHaze(dir, surfaceY / dir.y, distance, waterTransmittance);
            transmittance *= waterTransmittance;
        }
        return scattered;
    }
    return volumetricFog(dir, distance, transmittance);
}

// How far a reflection found at screen position uv (previousUv in the frame it's read from) is trusted near the
// screen's edges, where the scene it reflects runs out: faded within 10% of an edge, but sideways only as far as
// the hit lies sideways of this pixel. On a flat mirror (water) the reflection lies almost straight above the
// pixel, so the water along the screen's sides lost its reflections though they were on screen.
float reflectionEdgeFade(vec2 uv, vec2 previousUv) {
    vec2 edge = min(min(uv, 1.0 - uv), min(previousUv, 1.0 - previousUv));
    float drift = smoothstep(0.0, 0.05, abs(uv.x - texCoord.x));
    float sideways = 1.0 - (1.0 - smoothstep(0.0, 0.1, edge.x)) * drift;
    return min(sideways, smoothstep(0.0, 0.1, edge.y));
}

// Bedrock's screen-space reflections (ScreenSpaceReflections; reflection_configuration.pc.json: on below
// roughness 0.4, fading from 0.3), for every smooth surface, not only water. The mirror ray is marched through
// the G-buffer's depth; a hit takes the previous frame's HDR colour there. rgb: colour, a: confidence.
const int SSR_STEPS = 48;
vec4 terrainReflection(vec3 origin, vec3 direction) {
    float stepLength = 0.2;
    float travelled = 0.0;
    for (int i = 0; i < SSR_STEPS; i++) {
        travelled += stepLength;
        stepLength *= 1.12;
        vec3 p = origin + direction * travelled;
        vec4 clip = ViewProjection * vec4(p, 1.0);
        if (clip.w <= 0.0) {
            return vec4(0.0);
        }
        vec3 ndc = clip.xyz / clip.w;
        vec2 uv = ndc.xy * 0.5 + 0.5;
        if (any(lessThan(uv, vec2(0.0))) || any(greaterThan(uv, vec2(1.0)))) {
            return vec4(0.0);
        }
        float sceneDepth = texture(Depth, uv).r;
        if (sceneDepth <= 0.0) {
            continue;
        }
        vec4 scene = InverseViewProjection * vec4(ndc.xy, sceneDepth, 1.0);
        float sceneDistance = length(scene.xyz / scene.w);
        float rayDistance = length(p);
        if (rayDistance > sceneDistance && rayDistance - sceneDistance < max(stepLength * 2.0, 0.5)) {
            // The hit is read from the previous frame's image, so where it was on screen then: reprojected through
            // the previous frame's camera (view bobbing and movement otherwise shift what's picked up, which
            // showed as bright outlines along block edges).
            vec4 previousClip = PreviousViewProjection * vec4(p + CameraMotion.xyz, 1.0);
            if (previousClip.w <= 0.0) {
                return vec4(0.0);
            }
            vec2 previousUv = previousClip.xy / previousClip.w * 0.5 + 0.5;
            if (any(lessThan(previousUv, vec2(0.0))) || any(greaterThan(previousUv, vec2(1.0)))) {
                return vec4(0.0);
            }
            // Fade near the screen's edges (fading_distance), where the reflected scene runs out.
            return vec4(texture(PreviousScene, previousUv).rgb, reflectionEdgeFade(uv, previousUv));
        }
    }
    return vec4(0.0);
}

// Bedrock's caustics multiplier (DeferredMixedResolutionCaustics), on direct light: on every surface while the
// camera is under water; from above, on what's under water (the point is nudged off its surface into the
// water, so a pool's walls count too). The sheet repeats every 1/scale blocks across world XZ.
float causticsMultiplier(vec3 position, vec3 n) {
    if (UnderwaterParams.y < 0.0) {
        return 1.0;
    }
    if (UnderwaterParams.x < 0.5 && !inWaterColumn(waterTestPointOn(position, n))) {
        return 1.0;
    }
    vec2 world = (position.xz + CameraGridOffset.xz) * UnderwaterParams.z;
    vec2 size = vec2(textureSize(CausticsMap, 0));
    float frames = max(floor(size.y / size.x), 1.0);
    vec2 uv = vec2(fract(world.x), (UnderwaterParams.y + fract(world.y)) / frames);
    float pattern = texture(CausticsMap, uv).r * 2.0 * clamp(n.y, 0.0, 1.0);
    float power = UnderwaterParams.w;
    return pow(max(pattern, 1e-6), power) * (power + 1.0);
}

// Java builds its cloud mesh from the cells within ceil(range / 12) cells of the camera's cell; every point
// closer than about 1.5 cells inside that is always covered (clouds/clouds.fsh fades the mesh out over the last
// quarter of that radius).
float cloudMeshEdge() {
    if (FarClouds.z > 0.0) {
        return FarClouds.z; // the handover (CloudShadows.handover)
    }
    float cells = ceil(max(FarClouds.x, 1.0) / CLOUD_CELL);
    return max((cells - 1.5) * CLOUD_CELL, CLOUD_CELL);
}

#define CLOUD_COVERAGE CloudCoverage
#include <bedrockvisuals:far_clouds.glsl>

// Bedrock's clouds beyond Java's mesh (far_clouds.glsl), from where the mesh hands over.
vec4 farClouds(vec3 dir, float maxDistance, float footprint) {
    return farCloudsBeyond(dir, maxDistance, footprint, cloudMeshEdge());
}

// The view direction through a screen position, from two points along its ray, not from the camera to the
// near plane: view bobbing moves the camera by about as much as the near plane's distance, which tipped every
// sky direction up and down while walking (and the horizon's colours with it).
vec3 viewRay(vec2 uv) {
    vec4 near = InverseViewProjection * vec4(uv * 2.0 - 1.0, 1.0, 1.0);
    vec4 far = InverseViewProjection * vec4(uv * 2.0 - 1.0, 0.001, 1.0);
    return normalize(far.xyz / far.w - near.xyz / near.w);
}

// Distance to Distant Horizons' terrain at a screen position, from its own depth and projection; negative
// where it drew none.
float distantDistanceIn(sampler2D map, vec2 uv) {
    float d = texture(map, uv).r;
    bool cleared = DistantParams.y > 0.5 ? d <= 0.0 : d >= 1.0;
    if (cleared) {
        return -1.0;
    }
    float z = DistantParams.z > 0.5 ? d : d * 2.0 - 1.0;
    vec4 view = DistantInverseProjection * vec4(uv * 2.0 - 1.0, z, 1.0);
    return length(view.xyz / view.w);
}

float distantDistance(vec2 uv) {
    return distantDistanceIn(DistantDepth, uv);
}

// Distant Horizons' water, which DH draws as flat translucent colour: shaded here as the water pass shades
// Java's (water/terrain.fsh), with the ground under it lit like other terrain. A flat surface (DH has no
// per-texel normals out there) of water_still_grey's mean roughness 0.085 and the grey texel's F0, the
// water's extinction along the path to the ground, its sky reflection through Bedrock's split-sum term, and
// the sun's glint.
// Screen-space reflection for Distant Horizons' water: the mirror ray marched against both Java's depth and
// DH's (terrainReflection sees only Java's, and its steps are sized for nearby surfaces), in steps that grow
// with the distance from the camera. The hit is read from the previous frame's image, as for terrain.
const int DISTANT_SSR_STEPS = 40;
// The scene's distance from the camera at camera-relative point p's pixel (Java's depth, else DH's), and the
// pixel's screen position; false off the screen or where neither drew anything.
bool distantSceneAt(vec3 p, out float sceneDistance, out vec2 uv) {
    sceneDistance = -1.0;
    uv = vec2(-1.0);
    vec4 clip = ViewProjection * vec4(p, 1.0);
    if (clip.w <= 0.0) {
        return false;
    }
    vec3 ndc = clip.xyz / clip.w;
    uv = ndc.xy * 0.5 + 0.5;
    // Off the screen the ray misses and the scene probe reflects what lies there (held to the screen's sides, a
    // ray leaving sideways ran up the edge column: streaks).
    if (any(lessThan(uv, vec2(0.0))) || any(greaterThan(uv, vec2(1.0)))) {
        return false;
    }
    float sceneDepth = texture(Depth, uv).r;
    if (sceneDepth > 0.0) {
        vec4 scene = InverseViewProjection * vec4(ndc.xy, sceneDepth, 1.0);
        sceneDistance = length(scene.xyz / scene.w);
    } else if (DistantParams.x > 0.5) {
        sceneDistance = distantDistance(uv);
    }
    return sceneDistance >= 0.0;
}

vec4 distantReflection(vec3 origin, vec3 direction) {
    float stepLength = max(length(origin) * 0.01, 0.5);
    float travelled = 0.0;
    vec3 previous = origin;
    for (int i = 0; i < DISTANT_SSR_STEPS; i++) {
        travelled += stepLength;
        stepLength *= 1.15;
        vec3 p = origin + direction * travelled;
        float sceneDistance;
        vec2 uv;
        bool there = distantSceneAt(p, sceneDistance, uv);
        if (uv.x < 0.0) {
            return vec4(0.0); // off the screen
        }
        if (!there || length(p) <= sceneDistance) {
            previous = p;
            continue;
        }
        // Behind the scene: the crossing is refined between the last step in front and this one, and is a hit if
        // the refined point lies on the surface; else the ray passed behind something and goes on. (Taken only
        // within two steps of the surface, rays grazing up a far mountain's face, whose steps there are tens of
        // blocks long, jumped past it and found the sky: its reflection was cut off.)
        vec3 front = previous;
        vec3 back = p;
        for (int j = 0; j < 6; j++) {
            vec3 middle = (front + back) * 0.5;
            float middleScene;
            vec2 middleUv;
            if (distantSceneAt(middle, middleScene, middleUv) && length(middle) > middleScene) {
                back = middle;
            } else {
                front = middle;
            }
        }
        float backScene;
        vec2 hitUv;
        if (distantSceneAt(back, backScene, hitUv) && length(back) - backScene < max(length(back - front) * 4.0, 1.0)) {
            vec4 previousClip = PreviousViewProjection * vec4(back + CameraMotion.xyz, 1.0);
            if (previousClip.w <= 0.0) {
                return vec4(0.0);
            }
            vec2 previousUv = previousClip.xy / previousClip.w * 0.5 + 0.5;
            if (any(lessThan(previousUv, vec2(0.0))) || any(greaterThan(previousUv, vec2(1.0)))) {
                return vec4(0.0);
            }
            // Faded out towards the screen's edges, where the scene probe takes over.
            vec2 edge = min(min(hitUv, 1.0 - hitUv), min(previousUv, 1.0 - previousUv));
            float fade = smoothstep(0.0, 0.1, edge.y) * smoothstep(0.0, 0.05, edge.x);
            return vec4(texture(PreviousScene, clamp(previousUv, vec2(0.0), vec2(1.0))).rgb, fade);
        }
        previous = p;
    }
    return vec4(0.0);
}

vec3 distantWaterSurface(vec3 below, vec3 ray, float surface, float ground, vec3 sunDir, vec3 moonDir) {
    vec3 n = vec3(0.0, 1.0, 0.0);
    vec3 v = -ray;
    float nDotV = dot(n, v);
    if (nDotV <= 0.0) {
        return below; // seen from below its level: a side face, left as the ground behind it
    }
    // Bedrock's water_still_grey MERS averages 0.0852 roughness: the near water's at a distance, where its
    // maps are read at their coarsest.
    const float ROUGHNESS = 0.085;
    float fresnel = 0.02 + 0.98 * pow(1.0 - nDotV, 5.0);
    // F0 = mix(0.04, grey 0.371 (linear), metalness 0.0667), as for the near water.
    float f0 = mix(0.04, 0.371, 0.0667);
    float specularScale;
    if (DebugParams.z > 0.5) {
        vec2 ab = texture(BrdfLut, vec2(nDotV, 1.0 - ROUGHNESS)).rg;
        specularScale = f0 * ab.x + ab.y;
    } else {
        specularScale = (f0 + (1.0 - ROUGHNESS - f0) * pow(1.0 - nDotV, 5.0)) * (1.0 - 0.7 * ROUGHNESS);
    }
    vec3 mirror = reflect(ray, n);
    // DH's terrain has full sky light: the probe at IBLParameters.z 0.5.
    // Where its march below would have found the terrain on the screen, the probe's sky alone (sky.glsl).
    vec3 sky = AtmosphereZenith.w > 0.5 ? bedrockSkyReflectionFrom(ray * surface, mirror, ROUGHNESS, sunDir, moonDir)
            : mix(SkyColor.rgb, SkyHorizonColor.rgb, 0.3);
    vec3 glint = vec3(0.0);
    float nDotL = dot(n, sunDir);
    if (nDotL > 0.0) {
        vec3 h = normalize(sunDir + v);
        float fh = 0.02 + 0.98 * pow(1.0 - max(dot(h, v), 0.0), 5.0);
        float geometry = smithG1(nDotV, ROUGHNESS) * smithG1(nDotL, ROUGHNESS);
        glint = sunLight() * fh * ggx(max(dot(n, h), 0.0), ROUGHNESS) * geometry / (4.0 * nDotV);
    }
    // What lies beneath and the water's own light exactly as for the near water's (the lighting pass under
    // Java's water): WaterExtinction along the view, and the water's haze along this pixel's path (waterHaze,
    // with its shadows and the light volume's light). An older estimate (unshadowed, lit by the camera's sky
    // access) left DH's water greyer and brighter than Java's beside it.
    float path = min(max(ground - surface, 0.0), 64.0);
    vec3 hazeTransmittance;
    vec3 haze = waterHaze(ray, surface, surface + path, hazeTransmittance);
    // The probe at IBLParameters.z 0.5, replaced by SSR where that hits (Bedrock's is mirror-only, and this
    // flat water's roughness is under its 0.3 cut-off), as for the near water.
    vec3 reflection = sky * 0.5;
    vec4 traced = distantReflection(ray * surface + n * 0.05, mirror);
    reflection = mix(reflection, traced.rgb, traced.a);
    vec3 beneath = below * exp(-UnderwaterMedium.rgb * path) * hazeTransmittance;
    // The water views split DH's water as they split Java's (the water pass is see-through in 3 and 4, and
    // draws only its surface in 5): 3 its haze, 4 what lies beneath, 5 its surface's reflection and glint.
    int view = int(DebugParams.w + 0.5);
    if (view == 3) {
        return haze;
    } else if (view == 4) {
        return beneath;
    } else if (view == 5) {
        return specularScale * reflection + glint;
    }
    return specularScale * reflection + glint + (1.0 - fresnel) * (beneath + haze);
}

// Distant Horizons' terrain carries only colour and depth: the normal is rebuilt from the depth of the
// neighbouring pixels (the nearer one on each side, so edges don't bend it), facing the camera.
vec3 distantNormal(vec2 uv, vec3 position) {
    vec2 texel = 1.0 / vec2(textureSize(DistantDepth, 0));
    vec3 neighbours[4];
    vec2 offsets[4] = vec2[](vec2(texel.x, 0.0), vec2(-texel.x, 0.0), vec2(0.0, texel.y), vec2(0.0, -texel.y));
    for (int i = 0; i < 4; i++) {
        float d = distantDistance(uv + offsets[i]);
        neighbours[i] = d < 0.0 ? position : viewRay(uv + offsets[i]) * d;
    }
    vec3 dx = length(neighbours[0] - position) < length(neighbours[1] - position)
            ? neighbours[0] - position : position - neighbours[1];
    vec3 dy = length(neighbours[2] - position) < length(neighbours[3] - position)
            ? neighbours[2] - position : position - neighbours[3];
    vec3 n = normalize(cross(dx, dy));
    if (any(isnan(n)) || dot(n, n) < 0.5) {
        n = vec3(0.0, 1.0, 0.0);
    }
    return dot(n, position) > 0.0 ? -n : n;
}

void main() {
    float depth = texture(Depth, texCoord).r;
    vec3 ray = viewRay(texCoord);
    // The angle one pixel spans, for the far clouds (taken here, where every pixel runs it).
    float footprint = 0.5 * (length(dFdx(ray)) + length(dFdy(ray)));
    // A chunk Sodium has just started drawing is held back a few frames (columnHeld): DH's picture shows there
    // until everything that lights the chunk has caught up, so it doesn't come in for a frame or two with other
    // lighting.
    if (depth > 0.0 && DistantParams.x > 0.5) {
        vec4 javaWorld = InverseViewProjection * vec4(texCoord * 2.0 - 1.0, depth, 1.0);
        if (columnHeld(javaWorld.xyz / javaWorld.w) && distantDistance(texCoord) >= 0.0) {
            depth = 0.0;
        }
    }
    // Distant Horizons' terrain, where vanilla terrain doesn't cover the pixel: lit here like the rest, so it
    // matches the near terrain instead of carrying its own lighting and fog.
    float distant = depth <= 0.0 && DistantParams.x > 0.5 ? distantDistance(texCoord) : -1.0;
    // DH's water: where its final depth is nearer than the ground under it.
    float distantWater = depth <= 0.0 && DistantParams.x > 0.5 && DistantParams.w > 0.5
            ? distantDistanceIn(DistantWaterDepth, texCoord) : -1.0;
    bool distantWaterHere = distantWater >= 0.0 && (distant < 0.0 || distantWater < distant - 0.25);
    // DH closes its water off with side faces where its LODs stop at the loaded chunks' edge; seen through the
    // near water they were shaded as more water surface (a wall). A water face more than a block under sea
    // level is such a side: the ground behind it shows, and the near water above measures down to it.
    if (distantWaterHere && DistantLightmap.w < 0.0 && (ray * distantWater).y < DistantLightmap.w - 1.0) {
        distantWaterHere = false;
    }
    // DH may draw its water without writing depth: then its final colour differs from the ground's at the same
    // depth. Water there is assumed to lie at sea level (oceans; a lake above it keeps DH's own colour).
    bool distantTranslucent = false;
    if (!distantWaterHere && distant >= 0.0 && DistantParams.w > 0.5) {
        vec3 finalColor = texture(DistantFinalColor, texCoord).rgb;
        vec3 groundColor = texture(DistantColor, texCoord).rgb;
        distantTranslucent = any(greaterThan(abs(finalColor - groundColor), vec3(0.02)));
        float seaDistance = ray.y < -1e-3 ? DistantLightmap.w / ray.y : -1.0;
        if (distantTranslucent && DistantLightmap.w < 0.0 && seaDistance > 0.0 && seaDistance < distant - 0.25) {
            distantWater = seaDistance;
            distantWaterHere = true;
            distantTranslucent = false;
        }
    }
    // Seen through the near water: past the loaded chunks' edge the view from Java's water runs on under the
    // sea's surface to DH's ground, crossing DH's side faces there (DH closes its water off at its LODs'
    // edge), which read as DH's water at the sea's surface: a deep-water wall hanging under the chunk border.
    // Where the view crosses the sea's surface over a loaded column with water, what's beyond is under Java's
    // water: DH's ground, dimmed below by the water above it (the water column map carries DH's seabed there).
    bool throughNearWater = false;
    if (distant >= 0.0 && UnderwaterParams.x < 0.5 && DistantLightmap.w < 0.0 && ray.y < -1e-3) {
        float seaDistance = DistantLightmap.w / ray.y;
        WaterColumn crossed;
        throughNearWater = seaDistance < distant && waterColumnAt(ray * (seaDistance + 0.05), crossed)
                && crossed.loaded;
        if (throughNearWater) {
            distantWaterHere = false;
            distantTranslucent = false;
        }
    }
    // DH puts its water's surface at the top of the block; Java's water under air stands at 8/9 of it. At sea
    // level, DH's water is put at Java's height, so the far water's reflections line up with the near water's
    // across the chunk edge.
    if (distantWaterHere && ray.y < -1e-3 && DistantLightmap.w < 0.0
            && abs((ray * distantWater).y - DistantLightmap.w) < 0.5) {
        distantWater = DistantLightmap.w / ray.y;
    }
    if (distantWaterHere && distant < 0.0) {
        distant = distantWater + 64.0; // nothing drawn under it: deep water
    }
    // The reflection source view (11, the flicker test's): only the water shows (its reflections are decided by
    // depth alone, so the scene can be black).
    if (abs(DebugParams.w - 11.0) < 0.5) {
        fragColor = vec4(0.0, 0.0, 0.0, 1.0);
        meterLuminance = vec4(0.18, 0.0, 0.0, 1.0);
        hdrColor = vec4(0.0, 0.0, 0.0, 1.0);
        return;
    }
    if (depth <= 0.0 && distant < 0.0 && DebugParams.w > 6.5 && DebugParams.w < 10.5) {
        // The far terrain views (7 to 10, the flicker test's): only Distant Horizons' terrain shows.
        fragColor = vec4(0.0, 0.0, 0.0, 1.0);
        meterLuminance = vec4(0.18, 0.0, 0.0, 1.0);
        hdrColor = vec4(0.0, 0.0, 0.0, 1.0);
        return;
    }
    if (depth <= 0.0 && distant < 0.0) {
        // No terrain (reversed depth: 0 is the cleared far plane): sky.
        if (AtmosphereZenith.w > 0.5) {
            // Bedrock's sky, exposed like everything else. Java's sky gradient was skipped and its sun, moon
            // and stars drawn over black (SkyRendererMixin), so the sky adds onto them: alpha 0 under the
            // premultiplied blend.
            vec3 sky = bedrockSkyRadiance(ray, normalize(SunDirection.xyz), normalize(MoonDirection.xyz))
                    * AtmosphereHorizon.w;
            // Bedrock's sun and moon, in the sky's HDR so they bloom; behind the far clouds and the fog.
            sky += celestialRadiance(ray);
            // Clouds beyond Java's cloud mesh, in front of the sky (and of Java's sun, moon and stars).
            vec4 clouds = farClouds(ray, 1e9, footprint);
            sky = mix(sky, clouds.rgb, clouds.a);
            // Volumetric fog in front of the sky, out to its far plane (under water, through the water above).
            vec3 fogTransmittance;
            vec3 fogLight = fogTo(ray * VOLUME_FAR, ray, VOLUME_FAR, 1.0, false, fogTransmittance);
            sky = sky * fogTransmittance + fogLight;
            meterLuminance = vec4(-dot(sky, LUMA), 0.0, 0.0, 1.0);
            hdrColor = vec4(sky, 1.0);
            // Premultiplied: where far clouds cover the sky they hide Java's sun, moon and stars behind it.
            fragColor = vec4(toDisplay(sky), clouds.a);
            return;
        }
        // Java's sky stays (alpha 0 adds nothing), but it's metered, as Bedrock's histogram counts the sky
        // too: its colours, horizon to zenith by the view's elevation, scaled to radiance.
        vec3 skyRadiance = DebugParams.y * mix(SkyHorizonColor.rgb, SkyColor.rgb, clamp(ray.y, 0.0, 1.0));
        // Negative marks sky for the meter's diagnostics; the histogram uses the magnitude (AutoExposure).
        meterLuminance = vec4(-dot(skyRadiance, LUMA), 0.0, 0.0, 1.0);
        hdrColor = vec4(0.0);
        fragColor = vec4(0.0);
        return;
    }

    vec3 albedo;
    vec3 n;
    vec4 mers;
    vec2 levels;
    vec3 position;
    if (distant >= 0.0) {
        // Distant Horizons' colour is its own lit terrain colour; it stands in for the albedo (level 1: no
        // normals or materials from it), with a rough dielectric material and full sky light.
        position = ray * distant;
        // DH multiplied its colour by Minecraft's lightmap (darker at night, warmer beside a light); divided back
        // out here, at the block light DH had there (DistantHeights' light map). With the full-sky lightmap
        // alone, terrain beside a far light kept the torch-yellow it was multiplied by and turned a dim
        // yellow-green at night, and it got no block light of its own.
        float farBlockLight = distantBlockLight(position);
        // Translucent terrain DH drew without depth that isn't sea-level water (a lake above it, ice): its own
        // colour, as before the ground was split from it.
        vec3 lodColor = (distantTranslucent ? texture(DistantFinalColor, texCoord).rgb : texture(DistantColor, texCoord).rgb)
                / max(farBlockLight > 0.0 ? distantLightmapAt(farBlockLight) : DistantLightmap.rgb, vec3(0.05));
        albedo = toLinear(clamp(lodColor, 0.0, 1.0));
        n = distantNormal(texCoord, position);
        mers = vec4(0.0, 0.0, 1.0, 0.0);
        levels = vec2(8.0 + 16.0 * farBlockLight, 248.0) / 256.0;
    } else {
        albedo = toLinear(texture(Albedo, texCoord).rgb);
        n = normalize(texture(Normal, texCoord).rgb * 2.0 - 1.0);
        mers = texture(Material, texCoord);
        levels = texture(Light, texCoord).rg;
        vec4 world = InverseViewProjection * vec4(texCoord * 2.0 - 1.0, depth, 1.0);
        position = world.xyz / world.w;
    }

    float metalness = mers.r;
    float emissive = mers.g;
    float roughness = clamp(mers.b, 0.05, 1.0);

    vec3 v = normalize(-position); // the camera is at the origin

    // Minecraft's light coordinates are (level * 16 + 8) / 256; map back to 0..1.
    vec2 light = clamp((levels * 256.0 - 8.0) / 240.0, 0.0, 1.0);
    float blockLight = light.x;
    float skyLight = light.y;

    vec3 diffuseColor = albedo * (1.0 - metalness);
    vec3 f0 = mix(vec3(0.04), albedo, metalness);
    // Sky light alone: the stand-in beyond the shadow map, and a guard inside it, since Sodium only hands the
    // shadow pass the chunks the camera sees, so a cave's roof may be missing from the map.
    float skyFallback = pow(skyLight, 4.0);
    // Bedrock's sky light heuristic: no sun or moon at all where there's no sky light.
    float skyGuard = skyLight > 0.0 ? 1.0 : 0.0;

    vec3 sunDir = normalize(SunDirection.xyz);
    vec3 moonDir = normalize(MoonDirection.xyz);
    bool moonCasts = ShadowParams.w > 0.5;
    float edgeFade;
    // Plants (tall grass, flowers, saplings) are crossed, two-sided quads: the only terrain whose faces aren't
    // axis-aligned. Their normal faces the camera (G-buffer), so seen from the shaded side it pointed away from
    // the sun: no sunlight, and the shadow test pushed out along it the wrong way (and over-biased, the face
    // side-on to the light). A thin sheet is lit from whichever side the light reaches, so for the sun and
    // moon (and their shadow test) the normal is turned towards the light.
    bool thinSheet = max(abs(n.x), max(abs(n.y), abs(n.z))) < 0.9;
    vec3 nSun = thinSheet && dot(n, sunDir) < 0.0 ? -n : n;
    vec3 nMoon = thinSheet && dot(n, moonDir) < 0.0 ? -n : n;
    vec3 nCaster = moonCasts ? nMoon : nSun;
    float mapped = shadowVisibility(snapToTexel(position, n), nCaster, moonCasts ? moonDir : sunDir, edgeFade);
    // Ray-traced shadows (RtShadows.java), when on: the same test, traced through every loaded chunk and entity,
    // in place of the cascades' (and of their fade at the edge of their range). The far terrain's heights still
    // shade it from beyond the loaded chunks, below.
    vec3 rtTint = vec3(1.0); // the colour stained glass gives the light that casts shadows (ray-traced only)
    if (RtShadowParams.x > 0.5 && distant < 0.0) {
        // rgb: the light let through, tinted by stained glass on the way: its brightest channel is the
        // visibility, and its colour (rtTint) tints the sun or moon below.
        vec3 rayTracedLight = texture(RtShadowMap, texCoord).rgb;
        float rayTraced = max(rayTracedLight.r, max(rayTracedLight.g, rayTracedLight.b));
        rtTint = rayTraced > 0.0 ? rayTracedLight / rayTraced : vec3(1.0);
        if (RtShadowParams.y > 0.5) {
            // The comparison view: red where the shadow maps light the point, green where the rays do, each as
            // the lighting below would use it (with the sky-light guards against casters missing from the maps).
            // Yellow: both lit; black: both shadowed; grey: facing away from the light or grazed by it (N.L under
            // 0.1: next to no light either way, and the two tests differ most there).
            float guard = 1.0;
            if (skyLight < 0.999) {
                vec3 from = snapToTexel(position, n) + nCaster * 0.05;
                guard = inLightVolume(from) ? voxelRayVisibility(from, moonCasts ? moonDir : sunDir, 64)
                        : underTerrain(from) ? 0.0 : 1.0;
            }
            float byMaps = (mapped < 0.0 ? skyFallback : mix(skyFallback, mapped * skyGuard, edgeFade)) * guard;
            float byRays = rayTraced * skyGuard; // the rays need no guard (below)
            fragColor = dot(nCaster, moonCasts ? moonDir : sunDir) < 0.1 ? vec4(0.3, 0.3, 0.3, 1.0)
                    : vec4(byMaps, byRays, 0.0, 1.0);
            meterLuminance = vec4(0.18, 0.0, 0.0, 1.0);
            hdrColor = vec4(0.0, 0.0, 0.0, 1.0);
            return;
        }
        mapped = rayTraced;
        edgeFade = 1.0;
    }
    float casterVisibility = mapped < 0.0 ? skyFallback : mix(skyFallback, mapped * skyGuard, edgeFade);
    // Underground, Sodium's cave culling leaves the rock and the surface above out of the sections it draws, so
    // out of the shadow map, and the sun reached cave floors that had some sky light. Any ray from a cave to the
    // sun crosses the rock right around it: where the sky light isn't full, the blocks towards the light are
    // walked through the light volume's solid-block channel, and the first solid one shades the point.
    // Farther from the camera than the light volume reaches (23 blocks up or down, 63 across), a point under its
    // column's terrain surface (the water column map's height map) is taken as shaded: in a big cave the lit
    // ledges high above the camera were out of the volume's reach and kept the shadow map's sun.
    // Not with ray-traced shadows: they trace every section built since it loaded, not only those the camera
    // sees, and the heuristic shaded the ground under a floating build (the test rooms) as if in a cave: the
    // column's top was the build, and where a ray left the volume (23 blocks above the camera) under it moved
    // with the camera's height, so the shadow's edge swept across the ground as the camera rose or sank.
    // With them, still the solid blocks in the volume (voxelRaySolidOnly): Sodium never builds rock it has had
    // no reason to draw, and a cave reached under water, its roof never seen, let the sun in.
    if (skyLight < 0.999 && casterVisibility > 0.0) {
        // From the texel's centre, as the shadow test: from the pixel's own point, the walk drew a solid block's
        // shadow (a roof's edge) as an exact line across the texels below it.
        vec3 from = snapToTexel(position, n) + nCaster * 0.05;
        if (RtShadowParams.x > 0.5 && distant < 0.0) {
            casterVisibility *= voxelRaySolidOnly(from, moonCasts ? moonDir : sunDir, 64);
        } else {
            casterVisibility *= inLightVolume(from) ? voxelRayVisibility(from, moonCasts ? moonDir : sunDir, 64)
                    : underTerrain(from) ? 0.0 : 1.0;
        }
    }
    if (DebugParams.w > 6.5 && DebugParams.w < 10.5) {
        // The far terrain views (GBufferDebugView; the flicker test compares frames of each): each input to
        // Distant Horizons' terrain's lighting alone, black elsewhere. 7 DH's colour as it hands it over;
        // 8 its depth (red: the distance's fraction of a block, green: of 16 blocks, blue: out to 2048);
        // 9 the normal rebuilt from its depth; 10 the sun's visibility (red: the shadow cascades, grey 0.5
        // outside them; green: the far terrain's heights; blue: both, as lit).
        vec3 shown = vec3(0.0);
        if (distant >= 0.0) {
            int mode = int(DebugParams.w + 0.5);
            if (mode == 7) {
                shown = texture(DistantColor, texCoord).rgb;
            } else if (mode == 8) {
                shown = vec3(fract(distant), fract(distant / 16.0), clamp(distant / 2048.0, 0.0, 1.0));
            } else if (mode == 9) {
                shown = n * 0.5 + 0.5;
            } else {
                vec3 towards = moonCasts ? moonDir : sunDir;
                float heights = distantHeightShadow(snapToTexel(position, n), towards, mapped >= 0.0);
                shown = vec3(mapped < 0.0 ? 0.5 : mapped, heights, casterVisibility * heights);
            }
        }
        fragColor = vec4(shown, 1.0);
        meterLuminance = vec4(0.18, 0.0, 0.0, 1.0);
        hdrColor = vec4(0.0, 0.0, 0.0, 1.0);
        return;
    }
    if (DebugParams.x > 2.5) {
        // The water view: what the water column map says about this pixel's surface. Blue: the column has
        // mapped water but the point isn't under it (depth beyond the colour shows how far above); cyan to
        // dark green: under the water, by depth (0 to 8 blocks), darker where the water gets less sky light;
        // grey: no water mapped in the column; dark red:
        // outside the map's range.
        vec3 tp = waterTestPoint(position);
        vec3 shown = vec3(0.35);
        if (distant >= 0.0) {
            // Distant Horizons' terrain: magenta where its water is shaded here, dark red where it isn't.
            fragColor = vec4(distantWaterHere ? vec3(0.9, 0.2, 0.9) : vec3(0.35, 0.0, 0.0), 1.0);
            meterLuminance = vec4(0.18, 0.0, 0.0, 1.0);
            hdrColor = vec4(0.0);
            return;
        }
        if (WaterColumnOrigin.w < 0.5 || max(abs(tp.x), abs(tp.z)) > WATER_COLUMN_RANGE) {
            shown = vec3(0.35, 0.0, 0.0);
        } else {
            WaterColumn column;
            bool mappedWater = waterColumnAt(tp, column);
            float underBy = depthBelowWaterSurface(tp);
            if (underBy >= 0.0) {
                shown = mix(vec3(0.0, 1.0, 1.0), vec3(0.0, 0.3, 0.0), clamp(underBy / 8.0, 0.0, 1.0));
                // Times the sky light the water there gets (dark under ledges and overhangs).
                shown *= 0.25 + 0.75 * max(waterColumnSkyLight(tp), 0.0);
            } else if (mappedWater) {
                shown = vec3(0.1, 0.2, 1.0);
            }
        }
        fragColor = vec4(shown, 1.0);
        meterLuminance = vec4(0.18, 0.0, 0.0, 1.0);
        hdrColor = vec4(0.0);
        return;
    }
    if (DebugParams.x > 0.5) {
        vec3 shown = mapped < 0.0 ? vec3(1.0, 0.0, 0.0) : vec3(mapped);
        // Orange where the far terrain's heights (DistantHeights) shade it.
        float far = distantHeightShadow(snapToTexel(position, n), moonCasts ? moonDir : sunDir, mapped >= 0.0);
        shown = mix(shown, vec3(1.0, 0.5, 0.0), 1.0 - far);
        if (DebugParams.x > 1.5) {
            // The cascade view: the shadow test tinted by the nearest cascade (white, yellow, cyan, magenta).
            int c = nearestCascade(snapToTexel(position, n));
            vec3 tint = c == 0 ? vec3(1.0) : c == 1 ? vec3(1.0, 1.0, 0.3) : c == 2 ? vec3(0.3, 1.0, 1.0)
                    : c == 3 ? vec3(1.0, 0.3, 1.0) : vec3(0.3);
            shown = (mapped < 0.0 ? 0.5 : 0.35 + 0.65 * mapped) * tint;
        }
        fragColor = vec4(shown, 1.0);
        meterLuminance = vec4(0.18, 0.0, 0.0, 1.0);
        hdrColor = vec4(0.0);
        return;
    }
    float sunVisibility = moonCasts ? skyFallback : casterVisibility;
    float moonVisibility = moonCasts ? casterVisibility : skyFallback;
    vec3 snapped = snapToTexel(position, n);
    sunVisibility = min(sunVisibility, cloudShadow(snapped, sunDir));
    moonVisibility = min(moonVisibility, cloudShadow(snapped, moonDir));
    // Far terrain beyond the cascades (Distant Horizons' hills), on near and far terrain alike.
    sunVisibility = min(sunVisibility, distantHeightShadow(snapped, sunDir, mapped >= 0.0));
    moonVisibility = min(moonVisibility, distantHeightShadow(snapped, moonDir, mapped >= 0.0));

    vec3 color = directLight(nSun, v, sunDir, sunLight() * sunVisibility * (moonCasts ? vec3(1.0) : rtTint),
            diffuseColor, f0, roughness);
    color += directLight(nMoon, v, moonDir, moonLight() * moonVisibility * (moonCasts ? rtTint : vec3(1.0)),
            diffuseColor, f0, roughness);
    color *= causticsMultiplier(position, n);
    // Bedrock's point lights (DiscreteIndirectCombinedLightingPass with PointLightShading): each declared light
    // block lights the surface from its centre out to its radius (its light level in blocks), by
    // saturate(1 - (d²/r²)²)² / max(d², 0.1) times its colour and intensity, through the shading model's GGX
    // specular and diffuse. Its shadow is one hard test per light (PointLightShadowTextureAtlas, a cube of depth per
    // light): here the blocks between the surface and the light, from the light volume; beyond the volume,
    // Minecraft's block light stands in (the light reaches only where it does).
    if (PointLightCount.x > 0.5) {
        float reach = smoothstep(0.0, 0.15, blockLight);
        int count = min(int(PointLightCount.x + 0.5), MAX_POINT_LIGHTS);
        vec3 from = position + n * 0.05;
        for (int i = 0; i < count; i++) {
            vec4 at = PointLights[i * 2];
            vec3 toLight = at.xyz - position;
            float d2 = dot(toLight, toLight);
            if (d2 >= at.w * at.w || d2 < 1e-6) {
                continue;
            }
            float falloff = clamp(1.0 - pow(d2 / (at.w * at.w + 1e-4), 2.0), 0.0, 1.0);
            float attenuation = falloff * falloff / max(d2, 0.1);
            float visible = voxelVisibility(from, at.xyz);
            if (visible < 0.0) {
                visible = reach;
            }
            if (visible <= 0.0) {
                continue;
            }
            vec3 radiance = PointLights[i * 2 + 1].rgb * attenuation * visible;
            color += directLight(n, v, toLight * inversesqrt(d2), radiance, diffuseColor, f0, roughness);
        }
    }

    // Bedrock's indirect light (DiscreteIndirectCombinedLightingPass), one colour whatever the normal:
    // max(block light + sky ambient × s × mix(s⁴, s², camera sky light), ambient floor), less where emissive.
    // LightingState holds Bedrock's captured terms.
    float cameraSky = sqrt(VolumeCamera.x) * 15.0 / 16.0;
    float skyCurve = skyLight * mix(pow(skyLight, 4.0), skyLight * skyLight, cameraSky);
    vec3 blockRadiance = BlockLightColor.rgb * blockLightRadiance(blockLight, position, n);
    // Ray-traced light from emissive texels (RtEmissive.java), when on: in place of the block light, or over the
    // given share of it (a floor that keeps dark places visible).
    // How much the point glows as a light standing in for block light (lava), when the traced light is on.
    float standInGlow = 0.0;
    if (RtEmissiveParams.x > 0.5 && distant < 0.0) {
        vec4 traced = texture(RtEmissiveMap, vec2(texCoord.x / 3.0, texCoord.y));
        // A face that stands in for its block's light (lava all over, glow lichen's berries) glows at its light
        // level: the traced light's alpha (RtEmissive's standInGlow, from the quad itself, at any distance).
        float standIn = traced.a;
        // Such a face glows as the traced light takes it to (every texel at its light level / 15, as glowstone's
        // texels glow at their emissive): seen lit by Bedrock's block light instead, lava looked like stone by a
        // torch while lighting the room. The traced light on it, mostly its neighbouring lava faces', isn't added
        // (that burnt it to a flat red).
        if (standIn > 0.0) {
            emissive = max(emissive, standIn);
            standInGlow = standIn;
        } else {
            // Only inside the grid that lists the lights (EmissiveLights: 128 blocks each way, up and down
            // too): past it no light reaches any point, and a far torch or lava pool lit its own block and
            // nothing around it. Towards the grid's faces the lights just outside it are missing too, so the
            // traced light hands over to Bedrock's block light over its outer 16 blocks.
            float inGrid = 0.0;
            if (RtLightGridCorner.w > 0.5) {
                vec3 local = position - RtLightGridCorner.xyz;
                vec3 margin = min(local, RtLightGridSize.xyz - local);
                inGrid = clamp(min(margin.x, min(margin.y, margin.z)) / 16.0, 0.0, 1.0);
            }
            blockRadiance = mix(blockRadiance, max(traced.rgb, blockRadiance * RtEmissiveParams.y), inGrid);
        }
    }
    // With the sky's light bounced (RtEmissive's skyBounce), the traced bounce has it in place of this term.
    // Where its cache has little history yet (alpha: how settled, RtEmissive), Bedrock's term fills the rest.
    vec4 tracedBounce = RtEmissiveParams.z > 0.5 && distant < 0.0
            ? texture(RtEmissiveMap, vec2((1.0 + texCoord.x) / 3.0, texCoord.y)) : vec4(0.0);
    float skyKept = RtEmissiveParams.z > 0.5 && RtEmissiveParams.w > 0.5 && distant < 0.0 ? 1.0 - tracedBounce.a : 1.0;
    vec3 indirect = max(blockRadiance + SkyColor.rgb * skyCurve * skyKept, AmbientColor.rgb);
    // Ray-traced bounce light (RtEmissive.java): the sun, moon and emitted light off other surfaces, over
    // Bedrock's indirect terms (its sky ambient isn't bounced, so nothing is counted twice).
    if (RtEmissiveParams.z > 0.5 && distant < 0.0) {
        indirect += tracedBounce.rgb * (RtEmissiveParams.w > 0.5 ? tracedBounce.a : 1.0);
    }
    color += diffuseColor * indirect * (1.0 - emissive);
    // The traced light's highlight on glossy surfaces (RtEmissive's third section, TexelCache's E): the texel's
    // light (emitted and bounced, over pi) taken as coming from the way it mostly comes, by how much it comes from
    // one way. With E the irradiance, a light from l gives f_spec(l) x E: the lights' reflections, and the bounce's
    // glossy part. Not on glowing faces (their own light).
    if (RtEmissiveParams.x > 0.5 && RtShadowParams.w < 0.5 && distant < 0.0 && standInGlow <= 0.0 && emissive < 0.99) {
        vec3 from = texture(RtEmissiveMap, vec2((2.0 + texCoord.x) / 3.0, texCoord.y)).xyz;
        float directed = min(length(from), 1.0);
        float glossNv = dot(n, v);
        if (directed > 0.02 && glossNv > 0.0) {
            vec3 l = from / length(from);
            float glossNl = dot(n, l);
            if (glossNl > 0.0) {
                vec3 tracedLight = texture(RtEmissiveMap, vec2(texCoord.x / 3.0, texCoord.y)).rgb;
                if (RtEmissiveParams.z > 0.5) {
                    tracedLight += texture(RtEmissiveMap, vec2((1.0 + texCoord.x) / 3.0, texCoord.y)).rgb;
                }
                vec3 h = normalize(l + v);
                vec3 fresnel = f0 + (1.0 - f0) * pow(1.0 - max(dot(h, v), 0.0), 5.0);
                float geometry = smithG1(glossNv, roughness) * smithG1(glossNl, roughness);
                vec3 brdf = fresnel * ggx(max(dot(n, h), 0.0), roughness) * geometry
                        / (4.0 * max(glossNv, 1e-4) * max(glossNl, 0.1));
                color += brdf * tracedLight * 3.14159265 * directed * (1.0 - emissive);
            }
        }
    }

    // Reflected sky: smooth and metallic surfaces mirror their surroundings. Until there are reflections, the
    // sky in the mirror direction stands in (Bedrock's own sky, else a gradient), fading out with roughness and
    // sky access.
    float nDotV = max(dot(n, v), 1e-4);
    vec3 mirror = reflect(-v, n);
    // The horizon color is the glow towards the sun at sunset; most of the horizon is closer to the zenith's
    // blue, so it gets at most 30% (at full weight, walls facing away from the sun turned pink).
    float horizonShare = 0.3 * (1.0 - clamp(mirror.y * 0.5 + 0.5, 0.0, 1.0));
    vec3 skyInMirror = AtmosphereZenith.w > 0.5 ? bedrockSkyReflection(mirror, mers.b, sunDir, moonDir)
            : mix(SkyColor.rgb, SkyHorizonColor.rgb, horizonShare);
    // Bedrock's split-sum term (DeferredIndirectSpecular): F0 × A + B, with (A, B) from its BRDF table at
    // (saturate(N·V), 1 - roughness). Without the install, Schlick's approximation with roughness.
    vec3 specularScale;
    if (DebugParams.z > 0.5) {
        vec2 ab = texture(BrdfLut, vec2(clamp(dot(n, v), 0.0, 1.0), 1.0 - mers.b)).rg;
        specularScale = f0 * ab.x + ab.y;
    } else {
        vec3 grazingF0 = max(vec3(1.0 - roughness), f0);
        specularScale = (f0 + (grazingF0 - f0) * pow(1.0 - nDotV, 5.0)) * (1.0 - 0.7 * roughness);
    }
    // Bedrock's sky reflection: faded in over sky light 12 to 15 (cubed), at IBLParameters.z 0.5.
    float iblFade = pow(clamp((skyLight * 15.0 - 12.0) / 3.0, 0.0, 1.0), 3.0) * 0.5;
    vec3 reflected = skyInMirror * iblFade;
    // Metals by torches (DeferredIndirectSpecular): where the reflected sky is dimmer, they reflect the block
    // light instead, BlockLightIndirectSpecularIntensity (0.1 in captures) of the block light's ambient term,
    // blended up from the ambient floor by its luminance (in Bedrock's units) and times the metalness.
    vec3 blockSpecular = blockRadiance * 0.1;
    float blockShare = clamp(dot(blockSpecular, LUMA) * 100.0, 0.0, 1.0); // AutoExposure.UNIT_SCALE
    blockSpecular = mix(AmbientColor.rgb, blockSpecular, blockShare) * metalness;
    if (dot(reflected, LUMA) < dot(blockSpecular, LUMA)) {
        reflected = blockSpecular;
    }
    // Off with the preset's SSR (low reflections): the probe alone.
    float ssrWeight = (1.0 - smoothstep(0.3, 0.4, roughness)) * step(0.5, SkyProbeParams.z);
    if (ssrWeight > 0.0) {
        vec4 traced = terrainReflection(position + n * 0.02, mirror);
        reflected = mix(reflected, traced.rgb, traced.a * ssrWeight);
    }
    // Glowing lava reflects as little as it is lit: its smooth flowing slopes mirrored the glowing lavafall
    // above them as pale pink patches over their own glow.
    color += reflected * specularScale * (1.0 - standInGlow);
    color += albedo * emissive * 2.0;
    if (distantWaterHere) {
        color = distantWaterSurface(color, ray, distantWater, distant, sunDir, moonDir);
        position = ray * distantWater;
    }

    // Distance fog: like Bedrock, the terrain fades into the sky behind it towards the render distance's edge.
    float fog = AtmosphereZenith.w > 0.5 ? bedrockFogAmount(length(position)) : 0.0;
    if (fog > 0.0) {
        // SurfaceRadianceUpscalePass fogs towards mix(UndergroundFogColor, sky, max(camera sky light, the
        // pixel's sky light)): enclosed spaces fog into the underground colour. Captured UndergroundFogColor:
        // 0 in air, (0, 0.016, 0.016) under water, scaled like the sky radiance (TUNE: its units weren't traced;
        // either way it is close to black).
        vec3 underground = UnderwaterParams.x > 0.5 ? vec3(0.0, 0.016, 0.016) * AtmosphereHorizon.w : vec3(0.0);
        float open = max(cameraSky, skyLight);
        vec3 fogColor = mix(underground, bedrockSkyRadiance(normalize(position), sunDir, moonDir) * AtmosphereHorizon.w, open);
        color = mix(color, fogColor, fog);
    }
    // Far clouds in front of the terrain (Distant Horizons' reaches past Java's cloud mesh).
    vec4 clouds = farClouds(ray, length(position), footprint);
    color = mix(color, clouds.rgb, clouds.a);

    vec3 viewDir = normalize(position);
    vec3 fogTransmittance;
    // The water's surface above this point, for reading the fog grid (fogTo): DH's water at its own surface,
    // anything under mapped water at its column's.
    // Under the water seen from above: where the water column map (or, for DH's ground seen through Java's
    // water, the sea) puts the point under a water surface, this pass dims it by the water above it along the
    // view and adds the water's own light (fogTo); the water pass then leaves it alone.
    // hdrColor's alpha tells the water pass which pixels this pass dimmed (0.5) so that it leaves exactly those
    // alone: the water pass reconstructs the point from its own geometry, and with view bobbing the two
    // reconstructions differ by up to a tenth of a block, enough to put a block's edge in the neighbouring
    // column for one pass and not the other (bright outlines round underwater blocks while walking).
    bool dimmedHere = false;
    float waterSurfaceY = 1.0; // relative to the camera; 1 for none
    // Tested a little off the surface along its face (waterTestPointOn): the floor's top face lies exactly on
    // the water body's bottom, a wall's face on its column's edge.
    vec3 testPoint = distant >= 0.0 ? waterTestPoint(position) : waterTestPointOn(position, n);
    if (UnderwaterParams.x < 0.5 && !distantWaterHere) {
        if (throughNearWater) {
            // DH's ground seen through Java's water: under the sea's surface, whether or not the map reaches
            // it (far off at a low angle it lies past the map, and was left undimmed: a dip in the water).
            dimmedHere = position.y < DistantLightmap.w;
            waterSurfaceY = DistantLightmap.w;
        } else {
            // DH's ground only in a column Sodium draws: DH's own water seen from above is its surface,
            // shaded by distantWaterSurface.
            WaterColumn testColumn;
            bool mapped = waterColumnAt(testPoint, testColumn);
            dimmedHere = mapped && (distant < 0.0 || testColumn.loaded) && depthBelowWaterSurface(testPoint) >= 0.0;
            if (dimmedHere) {
                waterSurfaceY = testColumn.surface - WaterColumnOrigin.y;
                // The view entered the water where it first met a surface, not necessarily over this point: under
                // an overhang the column's surface is the water's top under the rock, and the view came in through
                // the open water beside it (taken from there, a cave's haze and dimming were cut short: a dark
                // hole). Back along the view, where it crosses that height, the water there may go on up: then
                // that column's surface, and so on.
                for (int k = 0; k < 4 && viewDir.y < -1e-3; k++) {
                    vec3 crossing = viewDir * (waterSurfaceY / viewDir.y);
                    float above = depthBelowWaterSurface(waterTestPoint(crossing) + vec3(0.0, -0.05, 0.0));
                    if (above <= 0.05) {
                        break;
                    }
                    waterSurfaceY += above;
                }
            }
        }
    }
    vec3 fogLight = fogTo(position, viewDir, length(position), distantWaterHere ? position.y : waterSurfaceY,
            distantWaterHere, fogTransmittance);
    if (UnderwaterParams.x < 0.5 && abs(DebugParams.w - 6.0) < 0.5) {
        // The water flag view: green where this pass dimmed the water beneath (and flags it for the water
        // pass), red where the plain test point says under water but the face's one doesn't, blue where the
        // column has water but the point isn't in it, grey where no water is mapped.
        WaterColumn flagColumn;
        vec3 code = dimmedHere ? vec3(0.0, 0.8, 0.0)
                : depthBelowWaterSurface(waterTestPoint(position)) >= 0.0 ? vec3(0.9, 0.0, 0.0)
                : waterColumnAt(waterTestPoint(position), flagColumn) ? vec3(0.1, 0.2, 0.9) : vec3(0.35);
        fragColor = vec4(code, 1.0);
        meterLuminance = vec4(0.18, 0.0, 0.0, 1.0);
        hdrColor = vec4(0.0, 0.0, 0.0, dimmedHere ? 0.5 : 1.0);
        return;
    }
    if (dimmedHere) {
        // WaterExtinction along the view through the water above the point; without the fog grid the
        // volume's own 0.112 a block too (the march here doesn't hold it).
        float path = min(max(waterSurfaceY - position.y, 0.0) / max(-viewDir.y, 0.05), 64.0);
        color *= exp(-(FroxelParams.x > 0.5 ? UnderwaterMedium.rgb : waterScatterExtinction()) * path);
    }
    // The water views (GBufferDebugView): 3 the scattered light alone, 4 what lies beneath without it, 5 black
    // under the water surface's own light.
    // (DH's water is split by distantWaterSurface itself; its surface view keeps the fog's dimming in front,
    // as the water pass's surface view does.)
    if ((abs(DebugParams.w - 3.0) < 0.5 || abs(DebugParams.w - 5.0) < 0.5) && !distantWaterHere) {
        color = vec3(0.0);
    }
    if (abs(DebugParams.w - 4.0) < 0.5 || (abs(DebugParams.w - 5.0) < 0.5 && !distantWaterHere)) {
        fogTransmittance = vec3(1.0);
        fogLight = vec3(0.0);
    }
    if (abs(DebugParams.w - 5.0) < 0.5 && distantWaterHere) {
        fogLight = vec3(0.0);
    }
    color = color * fogTransmittance + fogLight;

    meterLuminance = vec4(dot(color, LUMA), 0.0, 0.0, 1.0);
    hdrColor = vec4(color, dimmedHere ? 0.5 : 1.0);
    // The local exposure debug view: mid-grey, which the local exposure pass multiplies by its factor.
    fragColor = abs(DebugParams.w - 1.0) < 0.5 ? vec4(vec3(0.5), 1.0) : vec4(toDisplay(color), 1.0);
}
