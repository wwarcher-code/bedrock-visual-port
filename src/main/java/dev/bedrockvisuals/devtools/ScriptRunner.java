package dev.bedrockvisuals.devtools;

import com.mojang.blaze3d.platform.NativeImage;
import dev.bedrockvisuals.BedrockVisualsClient;
import dev.bedrockvisuals.render.DeferredRenderer;
import dev.bedrockvisuals.render.GBufferDebugView;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.util.ArrayDeque;
import java.util.Locale;
import net.fabricmc.fabric.api.client.event.lifecycle.v1.ClientTickEvents;
import net.minecraft.client.InactivityFpsLimit;
import net.minecraft.client.Minecraft;
import net.minecraft.client.Screenshot;

/**
 * Drives the game from a file, for testing it where no one can type (a headless run, or a measured run on the
 * developer's PC): started only with {@code -Dbedrockvisuals.script=<file>}. Each client tick, lines appended to
 * the file since the last look run in order (only the new bytes are read; a line runs once it ends in a newline):
 * <ul>
 * <li>{@code /command} sends a command (the server's or a client one such as /bv);</li>
 * <li>{@code view <name>} shows a debug view by its enum name ({@code view OFF} for the normal picture);</li>
 * <li>{@code hud on|off}, {@code lighting on|off}, {@code fly on|off} (creative flight, so a teleport stays put);</li>
 * <li>{@code stop}, taken as soon as it is appended: drops the lines still queued and any wait;</li>
 * <li>{@code clouds off|fast|fancy}, {@code transparency on|off} (improved transparency) set those options;</li>
 * <li>{@code vsync on|off}, {@code maxfps <n>} (260 for unlimited; also keeps the game from capping its frame
 * rate while no one touches it);</li>
 * <li>{@code move <blocks per second>} flies the player on along where it looks, horizontally, every tick
 * ({@code move 0} stops);</li>
 * <li>{@code reload} reloads the resource packs (and with them the shaders);</li>
 * <li>{@code status <file>} writes the diagnostics report to a file;</li>
 * <li>{@code screenshot <file>} saves the game's picture (as the window shows it) as PNG;</li>
 * <li>{@code frametimes <seconds> <file>} records frame times (FrameTimes) to the file;</li>
 * <li>{@code wait <seconds>} holds the lines after it back for that long;</li>
 * <li>{@code raytest} runs the ray query smoke test again; {@code rtscene on|off} turns the ray-traced scene on or off;
 * {@code rtview <file>} saves a picture of the ray-traced scene from the camera (RtDebugView) as PNG;
 * {@code rtshadows off|on|compare} picks the sun and moon shadows (RtShadows), {@code rtsun <degrees>} the light's
 * angular radius for them; {@code rtemissive off|replace|floor}, {@code rtgain <x>}, {@code rtfloor <0..1>} and
 * {@code rtsamples <n>} set the ray-traced emissive light (RtEmissive); {@code rtbounce on|off} and
 * {@code rtbouncegain <x>} its bounce light;</li>
 * <li>{@code exposure lock|unlock} holds the exposure where it is, for comparing frames' brightness;</li>
 * <li>{@code quit} closes the game (saving the world).</li>
 * </ul>
 */
public final class ScriptRunner {
	private static Object flashback(String type, String method, Class<?>[] types, Object... args) {
		try {
			return Class.forName(type).getMethod(method, types).invoke(null, args);
		} catch (ReflectiveOperationException e) {
			throw new IllegalStateException("Flashback " + type + "." + method + " failed", e);
		}
	}

	/**
	 * export &lt;folder&gt; &lt;start tick&gt; &lt;end tick&gt; &lt;width&gt; &lt;height&gt; [fps]: a PNG sequence of the open
	 * replay at 20 frames a second (or fps), from the camera where it is, as Flashback's export window would start it (the
	 * renderer's offline preset then runs: sub-frames, traced shadows and light).
	 */
	@SuppressWarnings({"unchecked", "rawtypes"})
	private static void startExport(Minecraft minecraft, String[] args) {
		try {
			Path folder = Path.of(args[0]);
			Files.createDirectories(folder);
			Class<?> settingsType = Class.forName("com.moulberry.flashback.exporting.ExportSettings");
			Object editor = Class.forName("com.moulberry.flashback.state.EditorStateManager").getMethod("getCurrent")
					.invoke(null);
			Class enumProjection = Class.forName("com.moulberry.flashback.combo_options.ExportProjection");
			Class enumContainer = Class.forName("com.moulberry.flashback.combo_options.VideoContainer");
			Class enumCodec = Class.forName("com.moulberry.flashback.combo_options.VideoCodec");
			var camera = minecraft.gameRenderer.mainCamera();
			Object settings = settingsType.getConstructors()[0].newInstance("bv-test", editor, camera.position(),
					camera.yRot(), camera.xRot(), Integer.parseInt(args[3]), Integer.parseInt(args[4]),
					Integer.parseInt(args[1]), Integer.parseInt(args[2]), Enum.valueOf(enumProjection, "PERSPECTIVE"),
					1f, args.length > 5 ? Double.parseDouble(args[5]) : 20.0, true, false, Enum.valueOf(enumContainer, "PNG_SEQUENCE"), Enum.valueOf(enumCodec, "H264"),
					"png", 20_000_000, false, false, true, false, null, folder, "%04d"); // no audio: a PNG sequence got its packets as files
			Class<?> jobType = Class.forName("com.moulberry.flashback.exporting.ExportJob");
			Object job = jobType.getConstructor(settingsType).newInstance(settings);
			Class.forName("com.moulberry.flashback.Flashback").getField("EXPORT_JOB").set(null, job);
			BedrockVisualsClient.LOGGER.info("[script] exporting ticks {} to {} to {}", args[1], args[2], folder);
			// Flashback switches the flawless-frames activator on from its export screen, not from the job: run
			// this way the offline preset (sub-frames, every trace pass) stayed off unless forced.
			dev.bedrockvisuals.render.OfflineRender.setForced(true);
			exportRunning = true;
			try {
				jobType.getMethod("run").invoke(job);
			} finally {
				exportRunning = false;
				dev.bedrockvisuals.render.OfflineRender.setForced(false);
			}
			Class.forName("com.moulberry.flashback.Flashback").getField("EXPORT_JOB").set(null, null);
			BedrockVisualsClient.LOGGER.info("[script] export done");
		} catch (ReflectiveOperationException | IOException | RuntimeException e) {
			BedrockVisualsClient.LOGGER.error("[script] export failed", e);
		}
	}

	private static Path script;
	/** Bytes of the file already taken in. */
	private static long position;
	/** The start of a line not yet ended by a newline. */
	private static final StringBuilder partial = new StringBuilder();
	private static final ArrayDeque<String> queued = new ArrayDeque<>();
	private static ByteBuffer buffer = ByteBuffer.allocate(4096);
	private static long waitUntil;
	/** Whether an export started by the script is running (tick: the script waits for it). */
	private static boolean exportRunning;
	private static double moveSpeed;

	private ScriptRunner() {
	}

	public static void register() {
		String file = System.getProperty("bedrockvisuals.script");
		if (file == null || file.isBlank()) {
			return;
		}
		script = Path.of(file);
		BedrockVisualsClient.LOGGER.info("[script] running lines appended to {}", script);
		ClientTickEvents.START_CLIENT_TICK.register(client -> FrameTimes.tickStart());
		ClientTickEvents.END_CLIENT_TICK.register(ScriptRunner::tick);
	}

	private static void tick(Minecraft minecraft) {
		FrameTimes.tickEnd();
		// An export runs its frames (and so client ticks) inside the export line: the script waits for it. Run on,
		// the next lines started a second export inside the first and quit the game under it, which then waited
		// for its replay server's tick forever.
		if (exportRunning) {
			return;
		}
		if (minecraft.player == null) {
			// Before a world (the title screen): only the lines that need none, so a script can open a replay.
			readAppended();
			while (!queued.isEmpty() && System.nanoTime() >= waitUntil) {
				String next = queued.peek().trim();
				String verb = next.split("\\s+", 2)[0];
				if (!verb.equals("wait") && !verb.equals("replay") && !verb.equals("quit") && !next.isEmpty()) {
					break;
				}
				queued.poll();
				try {
					run(minecraft, next);
				} catch (RuntimeException e) {
					BedrockVisualsClient.LOGGER.error("[script] line failed: {}", next, e);
				}
			}
			return;
		}
		// A scripted run keeps playing when the window loses focus: the pause menu Minecraft opens then covered
		// its screenshots. (The option itself is left alone, as options.txt would keep it.) Only while the script
		// has lines left or is waiting: a run left open for the developer to look round in closed the menu on
		// every Escape.
		readAppended();
		boolean busy = !queued.isEmpty() || System.nanoTime() < waitUntil;
		if (busy && minecraft.gui.screen() instanceof net.minecraft.client.gui.screens.PauseScreen) {
			minecraft.gui.setScreen(null);
		}
		if (moveSpeed != 0) {
			double yaw = Math.toRadians(minecraft.player.getYRot());
			double perTick = moveSpeed / 20.0;
			minecraft.player.setDeltaMovement(-Math.sin(yaw) * perTick, 0, Math.cos(yaw) * perTick);
		}
		readAppended();
		while (!queued.isEmpty() && System.nanoTime() >= waitUntil) {
			String line = queued.poll();
			try {
				run(minecraft, line);
			} catch (RuntimeException e) {
				BedrockVisualsClient.LOGGER.error("[script] line failed: {}", line, e);
			}
		}
	}

	/** Takes in what was appended to the file since the last look, queueing each completed line. */
	private static void readAppended() {
		long size;
		try {
			size = Files.size(script);
		} catch (IOException e) {
			return; // not there (yet)
		}
		if (size < position) {
			position = 0; // the file was started over
			partial.setLength(0);
		}
		if (size == position) {
			return;
		}
		try (FileChannel channel = FileChannel.open(script, StandardOpenOption.READ)) {
			channel.position(position);
			if (buffer.capacity() < size - position && size - position < 1 << 20) {
				buffer = ByteBuffer.allocate((int) (size - position));
			}
			buffer.clear();
			int read;
			while ((read = channel.read(buffer)) > 0) {
				position += read;
				buffer.flip();
				// Lines are ASCII in practice; a multi-byte character split between reads isn't worth handling.
				partial.append(StandardCharsets.UTF_8.decode(buffer));
				buffer.clear();
			}
		} catch (IOException e) {
			return;
		}
		int newline;
		while ((newline = partial.indexOf("\n")) >= 0) {
			String line = partial.substring(0, newline).strip();
			partial.delete(0, newline + 1);
			if (line.equals("stop")) {
				// Drops what's still queued and any wait, at once: a long capture run can be ended without
				// closing the game (while lines are left, the pause menu is kept shut).
				BedrockVisualsClient.LOGGER.info("[script] stop: {} lines dropped", queued.size());
				queued.clear();
				waitUntil = 0;
				moveSpeed = 0;
			} else if (!line.isEmpty() && !line.startsWith("#")) {
				queued.add(line);
			}
		}
	}

	private static void run(Minecraft minecraft, String line) {
		BedrockVisualsClient.LOGGER.info("[script] {}", line);
		if (line.startsWith("/")) {
			minecraft.player.connection.sendCommand(line.substring(1));
			return;
		}
		String[] parts = line.split("\\s+", 2);
		String argument = parts.length > 1 ? parts[1] : "";
		switch (parts[0]) {
			case "view" -> GBufferDebugView.setView(GBufferDebugView.View.valueOf(argument.toUpperCase(Locale.ROOT)));
			case "hud" -> {
				if (minecraft.gui.hud.isHidden() != argument.equals("off")) {
					minecraft.gui.hud.toggle();
				}
			}
			case "perspective" -> minecraft.options.setCameraType(switch (argument) {
				case "back" -> net.minecraft.client.CameraType.THIRD_PERSON_BACK;
				case "front" -> net.minecraft.client.CameraType.THIRD_PERSON_FRONT;
				default -> net.minecraft.client.CameraType.FIRST_PERSON;
			});
			case "lighting" -> DeferredRenderer.setEnabled(argument.equals("on"));
			case "taa" -> dev.bedrockvisuals.render.TemporalAA.setEnabled(argument.equals("on"));
			case "raytest" -> dev.bedrockvisuals.raytrace.RayQuerySmokeTest.rerun();
			case "rtscene" -> dev.bedrockvisuals.raytrace.RtScene.setEnabled(argument.equals("on"));
			case "rtview" -> dev.bedrockvisuals.raytrace.RtDebugView.request(Path.of(argument));
			case "rtshadows" -> dev.bedrockvisuals.raytrace.RtShadows.setMode(
					dev.bedrockvisuals.raytrace.RtShadows.Mode.valueOf(argument.toUpperCase(Locale.ROOT)));
			case "rtsun" -> dev.bedrockvisuals.raytrace.RtShadows.setSunRadius(Float.parseFloat(argument));
			case "rtemissive" -> dev.bedrockvisuals.raytrace.RtEmissive.setMode(
					dev.bedrockvisuals.raytrace.RtEmissive.Mode.valueOf(argument.toUpperCase(Locale.ROOT)));
			case "rtgain" -> dev.bedrockvisuals.raytrace.RtEmissive.setGain(Float.parseFloat(argument));
			case "rtfloor" -> dev.bedrockvisuals.raytrace.RtEmissive.setFloor(Float.parseFloat(argument));
			case "exposure" -> dev.bedrockvisuals.render.AutoExposure.lock(argument.equals("lock"));
			case "rtexportsamples" -> dev.bedrockvisuals.raytrace.RtEmissive.setOfflineSamples(Integer.parseInt(argument));
			case "rtlights" -> dev.bedrockvisuals.raytrace.EmissiveLights.dump(Path.of(argument));
			case "rtbounce" -> dev.bedrockvisuals.raytrace.RtEmissive.setBounce(argument.equals("on"));
			case "rtentities" -> dev.bedrockvisuals.raytrace.RtEmissive.setEntityLights(argument.equals("on"));
			case "settings" -> {
				// Sodium's video settings at one of this mod's pages ("settings 1"; "settings close" closes them).
				if (argument.equals("close")) {
					minecraft.gui.setScreen(null);
				} else {
					minecraft.gui.setScreen(dev.bedrockvisuals.compat.SodiumOptions.screen(
							argument.isEmpty() ? 0 : Integer.parseInt(argument)));
				}
			}
			// Flashback, by reflection (it is a runtime-only dependency): open a replay, export a range of it.
			case "replay" -> flashback("com.moulberry.flashback.Flashback", "openReplayWorld",
					new Class<?>[] {Path.class}, Path.of(argument));
			case "export" -> startExport(minecraft, argument.split("\s+"));
			case "overscan" -> dev.bedrockvisuals.render.ExportOverscan.setFactor(Float.parseFloat(argument));
			case "smoothplayer" -> dev.bedrockvisuals.render.ReplaySmoothing.setEnabled(argument.equals("on"));
			case "rthighlight" -> dev.bedrockvisuals.raytrace.RtEmissive.setHighlight(argument.equals("on"));
			case "rtsky" -> dev.bedrockvisuals.raytrace.RtEmissive.setSkyBounce(argument.equals("on"));
			case "rtskip" -> dev.bedrockvisuals.raytrace.RtEmissive.setSkipSettled(argument.equals("on"));
			case "rtbouncegain" -> dev.bedrockvisuals.raytrace.RtEmissive.setBounceGain(Float.parseFloat(argument));
			case "rtsamples" -> dev.bedrockvisuals.raytrace.RtEmissive.setSamples(Integer.parseInt(argument));
			case "offline" -> {
				if (argument.equals("on") || argument.equals("off")) {
					dev.bedrockvisuals.render.OfflineRender.setForced(argument.equals("on"));
				} else if (argument.equals("last") || argument.equals("average")) {
					dev.bedrockvisuals.render.OfflineRender.setLastOnly(argument.equals("last"));
				} else {
					dev.bedrockvisuals.render.OfflineRender.setSamples(Integer.parseInt(argument));
				}
			}
			case "taatune" -> {
				String[] v = argument.split("\\s+");
				dev.bedrockvisuals.render.TemporalAA.tune(Float.parseFloat(v[0]), Float.parseFloat(v[1]),
						Float.parseFloat(v[2]));
			}
			case "taadebug" -> dev.bedrockvisuals.render.TemporalAA.setDebugMode(Integer.parseInt(argument));
			case "reload" -> minecraft.reloadResourcePacks();
			case "clouds" -> minecraft.options.cloudStatus().set(net.minecraft.client.CloudStatus.valueOf(
					argument.toUpperCase(Locale.ROOT)));
			case "transparency" -> minecraft.options.improvedTransparency().set(argument.equals("on"));
			case "vsync" -> minecraft.options.enableVsync().set(argument.equals("on"));
			case "maxfps" -> {
				minecraft.options.framerateLimit().set(Integer.parseInt(argument));
				minecraft.options.inactivityFpsLimit().set(InactivityFpsLimit.MINIMIZED);
			}
			case "fly" -> {
				minecraft.player.getAbilities().flying = argument.equals("on");
				minecraft.player.onUpdateAbilities();
			}
			case "move" -> {
				moveSpeed = Double.parseDouble(argument);
				if (moveSpeed == 0) {
					minecraft.player.setDeltaMovement(0, 0, 0);
				}
			}
			case "wait" -> waitUntil = System.nanoTime() + (long) (Double.parseDouble(argument) * 1e9);
			case "screenshot" -> screenshot(minecraft, Path.of(argument));
			case "probe" -> {
				// probe <file> [x y ...]: the crosshair, or each pixel (of the window) given.
				String[] a = argument.split("\\s+");
				if (a.length == 1) {
					probe(minecraft, Path.of(a[0]), -1, -1);
				} else {
					for (int i = 1; i + 1 < a.length; i += 2) {
						probe(minecraft, Path.of(a[0] + "_" + a[i] + "_" + a[i + 1] + ".txt"),
								Double.parseDouble(a[i]), Double.parseDouble(a[i + 1]));
					}
				}
			}
			case "quit" -> minecraft.stop();
			case "frametimes" -> {
				String[] args = argument.split("\\s+", 2);
				FrameTimes.start(Double.parseDouble(args[0]), Path.of(args[1]));
			}
			case "status" -> {
				DiagnosticsReport report = new DiagnosticsReport("Bedrock Visuals status");
				report.lightingAt("now");
				report.logExcerpt(minecraft.gameDirectory.toPath());
				try {
					Files.writeString(Path.of(argument), report.text(), StandardCharsets.UTF_8);
				} catch (IOException e) {
					BedrockVisualsClient.LOGGER.error("[script] could not write {}", argument, e);
				}
			}
			default -> BedrockVisualsClient.LOGGER.warn("[script] unknown line: {}", line);
		}
	}

	/**
	 * Writes the block under the crosshair, looking through fluids, and the block columns (block, fluid, sky light)
	 * in a 7 x 7 square around it, from a few blocks above the highest water down to below the hit.
	 */
	private static void probe(Minecraft minecraft, Path file, double pixelX, double pixelY) {
		var player = minecraft.player;
		var level = minecraft.level;
		if (player == null || level == null) {
			return;
		}
		net.minecraft.world.phys.Vec3 eye = player.getEyePosition();
		net.minecraft.world.phys.Vec3 forward = player.getViewVector(1f);
		if (pixelX >= 0) {
			// The pixel's ray: Minecraft's vertical field of view, the window's aspect.
			double tan = Math.tan(Math.toRadians(minecraft.options.fov().get()) / 2);
			double aspect = (double) minecraft.getWindow().getWidth() / minecraft.getWindow().getHeight();
			double ndcX = pixelX / minecraft.getWindow().getWidth() * 2 - 1;
			double ndcY = 1 - pixelY / minecraft.getWindow().getHeight() * 2;
			net.minecraft.world.phys.Vec3 up = player.getUpVector(1f);
			net.minecraft.world.phys.Vec3 right = forward.cross(up).normalize();
			forward = forward.add(right.scale(ndcX * tan * aspect)).add(up.scale(ndcY * tan)).normalize();
		}
		net.minecraft.world.phys.Vec3 end = eye.add(forward.scale(256));
		var hit = level.clip(new net.minecraft.world.level.ClipContext(eye, end,
				net.minecraft.world.level.ClipContext.Block.OUTLINE, net.minecraft.world.level.ClipContext.Fluid.NONE,
				player));
		StringBuilder out = new StringBuilder();
		// The feet and the facing too, so a test can put the player back as it found them (/tp x y z yaw pitch).
		out.append("feet ").append(player.getX()).append(' ').append(player.getY()).append(' ').append(player.getZ())
				.append(" yaw ").append(player.getYRot()).append(" pitch ").append(player.getXRot()).append('\n');
		out.append("eye ").append(eye).append("\nhit ").append(hit.getType()).append(' ').append(hit.getLocation())
				.append(' ').append(hit.getBlockPos()).append(' ').append(hit.getDirection()).append('\n');
		net.minecraft.core.BlockPos h = hit.getBlockPos();
		var pos = new net.minecraft.core.BlockPos.MutableBlockPos();
		for (int dz = -3; dz <= 3; dz++) {
			for (int dx = -3; dx <= 3; dx++) {
				int x = h.getX() + dx;
				int z = h.getZ() + dz;
				out.append("column ").append(x).append(' ').append(z).append(" top(MB) ")
						.append(level.getHeight(net.minecraft.world.level.levelgen.Heightmap.Types.MOTION_BLOCKING, x, z))
						.append(" map[").append(dev.bedrockvisuals.render.WaterColumns.describe(level, x, z)).append("]:");
				for (int y = Math.max(h.getY() + 12, level.getSeaLevel() + 3); y >= h.getY() - 6; y--) {
					pos.set(x, y, z);
					var state = level.getBlockState(pos);
					String name = state.isAir() ? "." : state.getBlock().builtInRegistryHolder().key().identifier().getPath();
					if (!level.getFluidState(pos).isEmpty() && !name.equals("water")) {
						name += "+w";
					}
					out.append(' ').append(y).append('=').append(name).append('/')
							.append(level.getBrightness(net.minecraft.world.level.LightLayer.SKY, pos));
				}
				out.append('\n');
			}
		}
		try {
			Files.writeString(file, out.toString(), StandardCharsets.UTF_8);
		} catch (IOException e) {
			BedrockVisualsClient.LOGGER.error("[script] could not write {}", file, e);
		}
	}

	private static void screenshot(Minecraft minecraft, Path file) {
		Screenshot.takeScreenshot(minecraft.gameRenderer.mainRenderTarget(), (NativeImage image) -> {
			try (image) {
				Path parent = file.toAbsolutePath().getParent();
				if (parent != null) {
					Files.createDirectories(parent);
				}
				image.writeToFile(file);
				BedrockVisualsClient.LOGGER.info("[script] saved {}", file);
			} catch (IOException e) {
				BedrockVisualsClient.LOGGER.warn("[script] could not save {}", file, e);
			}
		});
	}
}
