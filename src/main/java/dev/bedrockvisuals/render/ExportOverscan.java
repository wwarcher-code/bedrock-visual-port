package dev.bedrockvisuals.render;

import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.blaze3d.pipeline.TextureTarget;
import com.mojang.blaze3d.systems.RenderSystem;
import dev.bedrockvisuals.BedrockVisualsClient;

/**
 * Overscan for Flashback's exports: each frame is rendered larger than the video, with the field of view widened
 * to match, and the video takes its centre. The screen-space reflections (and everything else that reads the
 * screen: SSR's march, the water's reflections, the fog grid) then see past the video's edges, where at the
 * frame's own size they ran off the screen and fell back to the sky probe, which is captured at the camera and
 * put the terrain beside the camera into far water's reflections. Real time never runs it: the margin costs
 * (factor²) the pixels.
 *
 * <p>The render target grows by whole pixels each side ({@link #marginX}, {@link #marginY}); the vertical field
 * of view is widened by exactly the height's ratio, and the projection's aspect (the target's) then widens the
 * horizontal one by exactly the width's, so the centre crop is the frame Flashback would have rendered.
 */
public final class ExportOverscan {
	/** TUNE: how much larger each axis is rendered (1 for none). */
	private static float factor = 1.5f;
	/** Set while a Flashback export with a perspective projection runs (FlashbackExportJobMixin). */
	private static boolean exporting;
	private static TextureTarget crop;

	private ExportOverscan() {
	}

	public static void setFactor(float value) {
		factor = Math.clamp(value, 1f, 3f);
		BedrockVisualsClient.LOGGER.info("[overscan] export overscan {}", factor);
	}

	/** An export with a perspective projection starts (true) or ends. */
	public static void setExporting(boolean value) {
		exporting = value;
		if (!value && crop != null) {
			crop.destroyBuffers();
			crop = null;
		}
	}

	public static boolean active() {
		return exporting && factor > 1.001f;
	}

	/** Pixels added each side of a frame size across. */
	public static int marginX(int width) {
		return active() ? Math.round(width * (factor - 1f) / 2f) : 0;
	}

	public static int marginY(int height) {
		return active() ? Math.round(height * (factor - 1f) / 2f) : 0;
	}

	/**
	 * The vertical field of view (degrees) widened for a frame height of {@code height} rendered at
	 * {@code height + 2 marginY}: tan(fov / 2) scaled by exactly their ratio.
	 */
	public static float widenFov(float fov, int renderedHeight) {
		if (!active() || renderedHeight <= 0) {
			return fov;
		}
		// renderedHeight = height + 2 margin, with margin = round(height (f - 1) / 2): the height recovered.
		int height = Math.round(renderedHeight / factor);
		while (height + 2 * marginY(height) > renderedHeight && height > 1) {
			height--;
		}
		while (height + 2 * marginY(height) < renderedHeight) {
			height++;
		}
		double scale = renderedHeight / (double) height;
		return (float) Math.toDegrees(2.0 * Math.atan(scale * Math.tan(Math.toRadians(fov) / 2.0)));
	}

	/**
	 * The centre of the overscanned frame at the size Flashback asked for: a copy of {@code source}'s colour less
	 * the margins (or {@code source} itself when there is no overscan).
	 */
	public static RenderTarget cropped(RenderTarget source) {
		if (!active()) {
			return source;
		}
		int width = source.width;
		int height = source.height;
		int innerWidth = innerSize(width, true);
		int innerHeight = innerSize(height, false);
		if (innerWidth == width && innerHeight == height) {
			return source;
		}
		if (crop == null || crop.width != innerWidth || crop.height != innerHeight) {
			if (crop != null) {
				crop.destroyBuffers();
			}
			crop = new TextureTarget("Bedrock Visuals export overscan crop", innerWidth, innerHeight,
					source.getColorTexture().getFormat(), null);
		}
		RenderSystem.getDevice().createCommandEncoder().copyTextureToTexture(source.getColorTexture(),
				crop.getColorTexture(), 0, 0, 0, (width - innerWidth) / 2, (height - innerHeight) / 2, innerWidth,
				innerHeight);
		return crop;
	}

	/** The margin each side of a rendered (overscanned) width, 0 without overscan. */
	public static int marginOf(int renderedWidth) {
		return active() ? (renderedWidth - innerSize(renderedWidth, true)) / 2 : 0;
	}

	/** The size whose overscanned size is {@code rendered} (the inverse of size + 2 margin). */
	private static int innerSize(int rendered, boolean across) {
		int size = Math.round(rendered / factor);
		while (size + 2 * (across ? marginX(size) : marginY(size)) > rendered && size > 1) {
			size--;
		}
		while (size + 2 * (across ? marginX(size) : marginY(size)) < rendered) {
			size++;
		}
		return size;
	}
}
