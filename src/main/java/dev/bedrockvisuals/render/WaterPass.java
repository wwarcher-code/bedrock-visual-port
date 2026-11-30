package dev.bedrockvisuals.render;

import com.mojang.blaze3d.buffers.Std140Builder;
import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.buffers.GpuBuffer;
import com.mojang.renderpearl.api.commands.RenderPass;
import com.mojang.renderpearl.api.pipeline.BindGroupLayout;
import com.mojang.renderpearl.api.pipeline.ColorTargetState;
import com.mojang.renderpearl.api.pipeline.RenderPipeline;
import com.mojang.renderpearl.api.pipeline.UniformType;
import com.mojang.renderpearl.api.textures.FilterMode;
import com.mojang.renderpearl.api.textures.GpuSampler;
import com.mojang.renderpearl.api.textures.GpuTexture;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import dev.bedrockvisuals.BedrockVisualsClient;
import dev.bedrockvisuals.bedrock.BedrockInputs;
import dev.bedrockvisuals.bedrock.WaterSettings;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.resources.Identifier;
import org.lwjgl.system.MemoryStack;

/**
 * Bedrock-style water in Sodium's translucent pass. Minecraft draws translucent terrain with order-independent
 * transparency, in three stages (depth bounds, transmittance, accumulate), each with its own pipeline. Each
 * gets a variant with the same color targets, bind groups and defines plus the water inputs: the G-buffer's
 * depth (how deep the water is, and what reflections hit), a copy of the lit scene before translucency (what
 * lies beneath the water, and the reflections' colors), the frame's lighting and grading, and the water data. The
 * shader shades water fragments and passes every other translucent block through as Sodium would, and
 * Minecraft's OIT composite blends the result over the deferred-lit terrain.
 */
public final class WaterPass {
	static final BindGroupLayout INPUTS = LocalExposure.withInputs(BindGroupLayout.builder()
			.withUniform("u_GBufferDepth", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("u_SceneColor", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("u_LitFlags", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("u_Reflections", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("LightingData", UniformType.UNIFORM_BUFFER)
			.withUniform("SkyProbe", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("SkyOnlyProbe", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("GradingData", UniformType.UNIFORM_BUFFER)
			.withUniform("WaterData", UniformType.UNIFORM_BUFFER)
			.withUniform("u_WaterNormal", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("u_WaterMers", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("u_WaterFlowNormal", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("u_WaterFlowMers", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("AtmosphereData", UniformType.UNIFORM_BUFFER)
			.withUniform("u_BrdfLut", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("u_ShadowMap3", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("u_CloudShadowMap", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("WaterColumnMap", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("LightVolumeMap", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("DistantDepth", UniformType.COMBINED_IMAGE_SAMPLER)
			.withUniform("DistantData", UniformType.UNIFORM_BUFFER)
			).build();
	/** std140 size of WaterData in water/terrain.fsh and reflection/march.fsh: ten vec4s. */
	private static final int DATA_SIZE = 10 * 16;
	/** The waves' floating origin snaps to this grid (blocks), so their positions stay small in floats. */
	private static final double WAVE_ORIGIN_GRID = 4096;
	/** The waves' clock wraps at this many seconds. */
	private static final double WAVE_PERIOD = 3600;

	/*
	 * Bedrock's water extinction per block, per channel (WaterExtinctionCoefficients in GPU captures of the
	 * default water, whose particle concentrations are all 0: 0.309041, 0.0610688, 0.0411471), which
	 * WaterExtinction applies along the view under the surface. The in-scattered light is the volumetric fog's
	 * (Underwater.java).
	 *
	 * Bedrock works the coefficients out at runtime from the water preset's particle concentrations, per biome,
	 * and how isn't in its files. Here a water with particles adds the common bio-optical terms to the captured
	 * clear water, at the sRGB primaries' dominant wavelengths (611, 549, 464 nm): chlorophyll (mg/m³)
	 * absorbs as A(λ)·C^E(λ) (after Bricaud et al. 1998) and scatters 0.3·C^0.62·(550/λ) (Gordon and Morel);
	 * suspended sediment (g/m³) absorbs 0.031·S·e^(-0.0123(λ-443)) (Babin et al. 2003) and scatters
	 * 0.5·S·(550/λ); CDOM, given as its absorption at 440 nm, absorbs cdom·e^(-0.014(λ-440)). Vanilla's water is
	 * exact; a pack's is an estimate (TUNE). The camera's biome's water is used, eased over a second or so as
	 * Bedrock blends biomes.
	 */
	private static final float[] CLEAR = {0.309041f, 0.0610688f, 0.0411471f};
	private static final float[] WAVELENGTHS = {611f, 549f, 464f};
	private static final float[] CHLOROPHYLL_A = {0.0074f, 0.0076f, 0.0423f};
	private static final float[] CHLOROPHYLL_E = {0.82f, 0.74f, 0.68f};
	private static final float[] ABSORPTION = CLEAR.clone();
	private static final float[] SCATTERING = {0f, 0f, 0f};
	private static final float[] TARGET_ABSORPTION = CLEAR.clone();
	private static final float[] TARGET_SCATTERING = {0f, 0f, 0f};
	private static long lastEase;

	/** Scattering per block, linear RGB. */
	static float[] scattering() {
		return SCATTERING.clone();
	}

	/** Extinction per block (absorption + scattering), linear RGB. */
	static float[] extinction() {
		return new float[] {ABSORPTION[0] + SCATTERING[0], ABSORPTION[1] + SCATTERING[1], ABSORPTION[2] + SCATTERING[2]};
	}

	/** Once a frame: the camera's biome's water, eased towards. */
	static void updateExtinction() {
		WaterSettings water = BedrockInputs.pack().map(pack -> pack.water(Underwater.currentBiomeWater())).orElse(null);
		float chlorophyll = water == null ? 0 : Math.max(water.chlorophyll(), 0);
		float sediment = water == null ? 0 : Math.max(water.suspendedSediment(), 0);
		float cdom = water == null ? 0 : Math.max(water.cdom(), 0);
		for (int i = 0; i < 3; i++) {
			float lambda = WAVELENGTHS[i];
			float absorption = CLEAR[i];
			float scattering = 0;
			if (chlorophyll > 0) {
				absorption += CHLOROPHYLL_A[i] * (float) Math.pow(chlorophyll, CHLOROPHYLL_E[i]);
				scattering += 0.3f * (float) Math.pow(chlorophyll, 0.62) * 550f / lambda;
			}
			absorption += 0.031f * sediment * (float) Math.exp(-0.0123 * (lambda - 443));
			scattering += 0.5f * sediment * 550f / lambda;
			absorption += cdom * (float) Math.exp(-0.014 * (lambda - 440));
			TARGET_ABSORPTION[i] = absorption;
			TARGET_SCATTERING[i] = scattering;
		}
		long now = RenderClock.nanos();
		float seconds = lastEase == 0 ? 10f : (now - lastEase) / 1e9f;
		lastEase = now;
		float t = 1f - (float) Math.exp(-seconds * 3f);
		for (int i = 0; i < 3; i++) {
			ABSORPTION[i] += (TARGET_ABSORPTION[i] - ABSORPTION[i]) * t;
			SCATTERING[i] += (TARGET_SCATTERING[i] - SCATTERING[i]) * t;
		}
	}

	private static final Map<RenderPipeline, RenderPipeline> VARIANTS = new ConcurrentHashMap<>();
	private static GpuBuffer data;
	/** The lit opaque scene, copied from the main target after the lighting pass. */
	private static GpuTexture scene;
	private static GpuTextureView sceneView;
	/** True between {@link #prepare} and the end of the frame's main pass, when the inputs are valid. */
	private static boolean ready;
	private static boolean failed;
	private static boolean reported;

	private WaterPass() {
	}

	/** The ripples' frame held still (the flicker test), or -1 while they animate. */
	private static int frozenFrame = -1;
	/**
	 * The ripples' own clock, in ticks: advanced by the game ticks each frame renders, so it only ever moves
	 * smoothly. The level's game time is set from the server's now and then, and each correction moved the
	 * ripples by part of a frame at once: with the frames blended, every reflection hopped every few seconds.
	 */
	private static double rippleTicks;
	/** The waves' own clock, in seconds (DoWaterSurfaceBuffer's time), held with the ripples. */
	private static double waveSeconds;

	/** Holds the ripples on one frame (true) or lets them animate again (false). */
	public static void freezeRipples(boolean freeze) {
		if (!freeze) {
			frozenFrame = -1;
		} else if (frozenFrame < 0) {
			frozenFrame = (int) (rippleTicks / 2) % Math.max(WaterSurfaceMaps.frames(), 1);
		}
	}

	/**
	 * Bedrock's waves (water/*.json "waves"; DoWaterSurfaceBuffer): WaveParams0 (enabled, frequency, octaves,
	 * depth), WaveParams1 (speed, shape, pull, mix), WaveParams2 (frequency scaling, speed scaling, time in
	 * seconds), WaveOrigin (the camera's xz from the waves' floating origin). Vanilla's default water has them off.
	 */
	private static void putWaves(Std140Builder builder) {
		WaterSettings.Waves waves = BedrockInputs.pack()
				.map(pack -> pack.water(Underwater.currentBiomeWater()))
				.map(WaterSettings::waves).orElse(null);
		if (frozenFrame < 0) {
			waveSeconds = (waveSeconds + RenderClock.frameDeltaTicks() / 20.0)
					% WAVE_PERIOD;
		}
		if (waves == null || !waves.enabled() || waves.octaves() <= 0) {
			builder.putVec4(0, 0, 0, 0).putVec4(0, 0, 0, 0).putVec4(0, 0, 0, 0).putVec4(0, 0, 0, 0);
			return;
		}
		net.minecraft.world.phys.Vec3 camera = Minecraft.getInstance().gameRenderer.mainCamera().position();
		builder.putVec4(1, waves.frequency(), Math.min(waves.octaves(), 64), waves.depth());
		builder.putVec4(waves.speed(), waves.shape(), waves.pull(), waves.mix());
		builder.putVec4(waves.frequencyScaling(), waves.speedScaling(), (float) waveSeconds, 0);
		builder.putVec4((float) (camera.x - Math.floor(camera.x / WAVE_ORIGIN_GRID) * WAVE_ORIGIN_GRID), 0,
				(float) (camera.z - Math.floor(camera.z / WAVE_ORIGIN_GRID) * WAVE_ORIGIN_GRID), 0);
	}

	/** The water extinction in use, for the diagnostics report. */
	public static String extinctionStatus() {
		float[] e = extinction();
		return String.format(java.util.Locale.ROOT, "%s: %.4f %.4f %.4f per block", Underwater.currentBiomeWater(),
				e[0], e[1], e[2]);
	}

	/** Whether a pack's water here has Bedrock's waves on. */
	public static String wavesStatus() {
		WaterSettings.Waves waves = BedrockInputs.pack()
				.map(pack -> pack.water(Underwater.currentBiomeWater()))
				.map(WaterSettings::waves).orElse(null);
		return waves != null && waves.enabled() ? "on, " + waves.octaves() + " octaves" : "off (the water here has none)";
	}

	/** The water's data (sprites, extinction, animation) for this frame, or null before the first. */
	static GpuBuffer data() {
		return data;
	}

	/** Called after the lighting pass: whether this frame's water can be shaded, and its data written. */
	public static void prepare(TextureAtlas blockAtlas, RenderTarget main, boolean lit) {
		ready = false;
		if (failed || !lit || LightingPass.lightingData() == null || LightingPass.atmosphereData() == null) {
			return;
		}
		try {
			copyScene(main);
			if (data == null) {
				data = RenderSystem.getDevice().createBuffer(() -> "Bedrock Visuals water data",
						GpuBuffer.USAGE_UNIFORM | GpuBuffer.USAGE_COPY_DST, DATA_SIZE);
			}
			try (MemoryStack stack = MemoryStack.stackPush()) {
				Std140Builder builder = Std140Builder.onStack(stack, DATA_SIZE);
				putRect(builder, blockAtlas.getSprite(Identifier.withDefaultNamespace("block/water_still")));
				putRect(builder, blockAtlas.getSprite(Identifier.withDefaultNamespace("block/water_flow")));
				builder.putVec4(ABSORPTION[0], ABSORPTION[1], ABSORPTION[2], 0);
				builder.putVec4(SCATTERING[0], SCATTERING[1], SCATTERING[2], 1);
				// Surface map animation: Bedrock's flipbook advances a frame every 2 ticks, like Java's water;
				// x is the frame, with its fraction.
				int frames = WaterSurfaceMaps.frames();
				rippleTicks = (rippleTicks + RenderClock.frameDeltaTicks())
						% (2.0 * Math.max(frames, 1));
				// w: from how far out (blocks) the water's side faces at the edge of the loaded chunks are dropped,
				// while Distant Horizons' terrain is lit here (0: never).
				float edge = DeferredRenderer.ownsDistantComposite()
						? Math.max(net.minecraft.client.Minecraft.getInstance().options.getEffectiveRenderDistance() - 2, 1)
								* 16f
						: 0f;
				// Where the animation is between its frames (the shader blends the two around it).
				float frame = frozenFrame >= 0 ? frozenFrame : (float) (rippleTicks / 2.0);
				builder.putVec4(frame, frames, BrdfLut.view() != null ? 1 : 0, edge);
				// Water's side faces against see-through blocks (leaves, glass, seagrass) use water_overlay;
				// without it they were drawn as plain tinted texture, bright blue.
				putRect(builder, blockAtlas.getSprite(Identifier.withDefaultNamespace("block/water_overlay")));
				putWaves(builder);
				RenderSystem.getDevice().createCommandEncoder().writeToBuffer(data.slice(), builder.get());
			}
			ready = true;
		} catch (RuntimeException e) {
			fail(e);
		}
	}

	private static void copyScene(RenderTarget main) {
		GpuTexture color = main.getColorTexture();
		if (scene == null || scene.getWidth(0) != main.width || scene.getHeight(0) != main.height
				|| scene.getFormat() != color.getFormat()) {
			if (scene != null) {
				sceneView.close();
				scene.close();
			}
			scene = RenderSystem.getDevice().createTexture(() -> "Bedrock Visuals scene before translucency",
					GpuTexture.USAGE_TEXTURE_BINDING | GpuTexture.USAGE_COPY_DST, color.getFormat(), main.width,
					main.height, 1, 1);
			sceneView = RenderSystem.getDevice().createTextureView(scene);
		}
		RenderSystem.getDevice().createCommandEncoder().copyTextureToTexture(color, scene, 0, 0, 0, 0, 0, main.width,
				main.height);
	}

	private static void putRect(Std140Builder builder, TextureAtlasSprite sprite) {
		builder.putVec4(sprite.getU0(), sprite.getV0(), sprite.getU1(), sprite.getV1());
	}

	/** Whether Sodium's translucent terrain should be drawn with the water variants this frame. */
	public static boolean isActive() {
		return ready && !failed;
	}

	/** Binds the water inputs on the render pass Sodium is about to draw translucent terrain into. */
	public static void bind(RenderPass pass) {
		GBuffer gbuffer = GBufferPass.gbuffer();
		GpuSampler nearest = RenderSystem.getSamplerCache().getClampToEdge(FilterMode.NEAREST);
		pass.setUniform("u_GBufferDepth", gbuffer.depthView(), nearest);
		pass.setUniform("u_SceneColor", sceneView, nearest);
		// The lighting pass's HDR scene, whose alpha marks what it dimmed under water (without it, the scene copy:
		// alpha 1 everywhere, so this pass dims all of it).
		pass.setUniform("u_LitFlags", BloomPass.hdrView() != null ? BloomPass.hdrView() : sceneView, nearest);
		// This frame's resolved reflections (ReflectionPass), or a texel saying there are none.
		GpuTextureView reflections = ReflectionPass.view();
		pass.setUniform("u_Reflections", reflections != null ? reflections : sceneView, nearest);
		pass.setUniform("LightingData", LightingPass.lightingData());
		// Bedrock's sky reflection probe (the shader reads it when AtmosphereData says it is there).
		pass.setUniform("SkyProbe", SkyProbe.view() != null ? SkyProbe.view() : gbuffer.depthView(),
				RenderSystem.getSamplerCache().getClampToEdge(FilterMode.LINEAR, true));
		pass.setUniform("SkyOnlyProbe", SkyProbe.skyView() != null ? SkyProbe.skyView() : gbuffer.depthView(),
				RenderSystem.getSamplerCache().getClampToEdge(FilterMode.LINEAR, true));
		pass.setUniform("GradingData", LightingPass.gradingData());
		pass.setUniform("WaterData", data);
		pass.setUniform("u_WaterNormal", WaterSurfaceMaps.normal(), nearest);
		pass.setUniform("u_WaterMers", WaterSurfaceMaps.mers(), nearest);
		pass.setUniform("u_WaterFlowNormal", WaterSurfaceMaps.flowNormal(), nearest);
		pass.setUniform("u_WaterFlowMers", WaterSurfaceMaps.flowMers(), nearest);
		pass.setUniform("AtmosphereData", LightingPass.atmosphereData());
		// Without Bedrock's table the shader approximates it (WaterData.Animation.z 0) and never reads this.
		pass.setUniform("u_BrdfLut", BrdfLut.view() != null ? BrdfLut.view() : WaterSurfaceMaps.mers(),
				RenderSystem.getSamplerCache().getClampToEdge(FilterMode.LINEAR));
		// Without a shadow map or cloud cells this frame the shader skips them (ShadowParams.x,
		// CloudShadowField.w), but every declared sampler must be bound.
		GpuTextureView outer = ShadowPass.depthView(ShadowPass.CASCADES - 1);
		pass.setUniform("u_ShadowMap3", outer != null ? outer : gbuffer.depthView(), nearest);
		pass.setUniform("u_CloudShadowMap", CloudShadows.view() != null ? CloudShadows.view() : gbuffer.depthView(),
				RenderSystem.getSamplerCache().getRepeat(FilterMode.NEAREST));
		pass.setUniform("WaterColumnMap", WaterColumns.view() != null ? WaterColumns.view() : gbuffer.depthView(), nearest);
		// Where the water is around the camera (waterExit); unread while LightVolumeOrigin.w says it isn't there.
		pass.setUniform("LightVolumeMap", LightVolume.view() != null ? LightVolume.view() : gbuffer.depthView(), nearest);
		// Distant Horizons' terrain, for reflections that reach past Java's (DistantData's flag says whether there
		// is any this frame; without it the placeholder is never read).
		pass.setUniform("DistantDepth", LightingPass.distantDepth() != null ? LightingPass.distantDepth()
				: gbuffer.depthView(), RenderSystem.getSamplerCache().getClampToEdge(FilterMode.NEAREST));
		pass.setUniform("DistantData", LightingPass.distantData());
		LocalExposure.bind(pass);
	}

	public static RenderPipeline variantOf(RenderPipeline sodium) {
		return VARIANTS.computeIfAbsent(sodium, WaterPass::build);
	}

	private static RenderPipeline build(RenderPipeline sodium) {
		RenderPipeline.Builder builder = SodiumPipelineVariants.copy(sodium, "water").withBindGroupLayout(INPUTS);
		// The OIT stages write different targets with their own blending; keep them exactly.
		List<ColorTargetState> targets = sodium.getColorTargetStates();
		for (int i = 0; i < targets.size(); i++) {
			builder.withColorTargetState(i, targets.get(i));
		}
		return builder.build();
	}

	/** The variant failed to build or compile: vanilla water until restart. */
	public static void fail(RuntimeException e) {
		if (!failed) {
			failed = true;
			BedrockVisualsClient.LOGGER.error("[water] water shading failed; vanilla water until restart", e);
		}
	}

	public static void reportFirstUse() {
		if (!reported) {
			reported = true;
			BedrockVisualsClient.LOGGER.info("[water] translucent terrain drawn with Bedrock water shading");
		}
	}

	/** A one-line summary for diagnostics. */
	public static String status() {
		return failed ? "FAILED (see log)" : reported ? "ok" : "not drawn yet";
	}
}
