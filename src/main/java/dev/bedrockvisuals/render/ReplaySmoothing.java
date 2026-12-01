package dev.bedrockvisuals.render;

/**
 * Smooth player movement in Flashback's replays. Flashback records the player's position on every frame the
 * recording session drew, several a tick, and in playback snaps the player to them as if they were evenly spaced
 * through each tick (AccurateEntityPositionHandler), with Minecraft's interpolation between frames turned off.
 * They were taken whenever the game drew a frame, unevenly at this renderer's frame rates, so the player's
 * movement played back with the recording's stutter in it. With this on, the player moves by its ticks, evenly 20
 * a second, interpolated between them on every frame as every other entity is (as single player looked before
 * its internal server).
 */
public final class ReplaySmoothing {
	private static boolean enabled = true;

	private ReplaySmoothing() {
	}

	public static boolean enabled() {
		return enabled;
	}

	public static void setEnabled(boolean value) {
		enabled = value;
	}
}
