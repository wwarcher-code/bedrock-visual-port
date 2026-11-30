package dev.bedrockvisuals.render;

import com.mojang.blaze3d.buffers.Std140Builder;
import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.GpuFormat;
import dev.bedrockvisuals.devtools.FrameTimes;
import com.mojang.renderpearl.api.device.GpuDevice;
import com.mojang.renderpearl.api.textures.GpuTexture;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import java.nio.ByteBuffer;
import net.caffeinemc.mods.sodium.client.render.SodiumWorldRenderer;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.tags.FluidTags;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.dimension.DimensionType;
import net.minecraft.world.level.levelgen.Heightmap;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.phys.Vec3;
import org.lwjgl.system.MemoryUtil;

/**
 * Where the water is around the camera, for the lighting pass: for each column, the top water body's surface
 * and the lowest water block under it.
 *
 * <p>Bedrock decides per pixel what's under water from its water prepass. PopulateVolume picks the water
 * medium between the water's front and back depths, so the light shafts in water show from above too.
 * DeferredMixedResolutionCaustics has no water test in its shader. From above, caustics show only on what's
 * under water, so the engine must limit that pass to the pixels behind the water surface. This renderer
 * lights the scene before Java draws the water, so it has no water depth then; this map stands in for it.
 *
 * <p>The map covers 512×512 columns (past any vanilla render distance this renderer is used at: with 256, the
 * last 10 to 20 blocks of water before Distant Horizons' fell outside it, a band of water shaded by the water
 * pass's fallback) and wraps on world coordinates, so a column always sits at the same
 * texel. The chunks Sodium draws are mapped when they change (remapChangedChunks); the rest, Distant Horizons'
 * heights past them, are visited {@link #ROWS_PER_FRAME} rows a frame (all of them every 16 frames) and written
 * again only where those heights or the chunk on the texels changed. The mod's per-frame CPU cost here was 0.5 to
 * 0.75 ms on average, rising to about 2 ms every 16 frames, as the whole band was encoded again; it's now 0.1 to
 * 0.4 ms.
 */
public final class WaterColumns {
	static final int SIZE = 512;
	/** A divisor of SIZE, so a band never runs past the last row. */
	private static final int ROWS_PER_FRAME = 32;
	/** How far down a water body is followed; deeper water counts as this deep. */
	private static final int MAX_DEPTH = 96;
	/** How far below a solid top block the map looks for water (overhangs over a lake's edge). */
	private static final int UNDER_COVER = 32;
	/**
	 * How thick a solid ledge under the surface can be for the water below it to count (a thicker run is the
	 * floor, which ends the scan). At 8, the seabed overhanging a hollow, often thicker, ended the scan: the
	 * hollow's floor fell outside the body, the lighting pass left it undimmed and the water pass shaded it as
	 * deep water (blue in the water flag view, a hard seam). Water deeper under the floor than this (a flooded
	 * cave seen from a dry one) isn't taken for the lake's.
	 */
	private static final int LEDGE_THICKNESS = 32;

	private static GpuTexture texture;
	private static GpuTextureView view;
	private static int nextRow;
	private static boolean any;
	private static int minY;
	/** Whether unloaded columns may take Distant Horizons' seabed with water to sea level (the overworld). */
	private static boolean seaFallback;
	/** The camera's x and z and the render distance in chunks, for {@link #sodiumDraws}. */
	private static double cameraX;
	private static double cameraZ;
	private static int renderDistance;
	/** The camera's height, for pools on floating builds ({@link #POOL_FLOORS}). */
	private static double cameraY;
	/**
	 * Per chunk holding a pool on a build floating over water: the highest of its pools' floors. The camera's
	 * height against it picks which water the columns map (the pool from above, the lake from under the build),
	 * so the chunk is mapped again when the camera crosses it.
	 */
	private static final it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap POOL_FLOORS =
			new it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap();
	/**
	 * Per chunk of the map (32 x 32, wrapping like the map): which chunk it was last checked for and whether
	 * Sodium drew it then. A chunk Sodium starts (or stops) drawing is mapped again at once: left to the row
	 * band, it was shaded for up to 16 frames as if Sodium weren't drawing it (as DH's water or none), a flash of
	 * different lighting as it came in.
	 */
	private static final long[] checkedChunk = new long[32 * 32];
	private static final boolean[] drawnChunk = new boolean[32 * 32];
	/**
	 * Per chunk of the map: whether Sodium had built the section of its surface (at its centre) when last
	 * checked. The hold (heldUntil) starts when that first happens, not when the sea level's section (drawnChunk)
	 * is built: on land that one is underground, and Sodium builds it only once its occlusion search reaches it,
	 * often with the player a chunk or two away; held then, a chunk long on screen went to DH's picture for a few
	 * frames as the player walked up to it.
	 */
	private static final boolean[] surfaceChunk = new boolean[32 * 32];
	/**
	 * The frame until which a chunk Sodium has just started drawing is held back: marked in the map (alpha 2)
	 * so the lighting pass shows DH's picture there and the water pass leaves its water out, until whatever
	 * lights it has caught up (a frame or two came in with other lighting even with the map current).
	 */
	private static final long[] heldUntil = new long[32 * 32];
	/** Frames a new chunk is held back. */
	private static final int HOLD_FRAMES = 5;
	private static long frame;
	/** The most chunks out from the camera's chunk that remapChangedChunks follows (the map's half-width, 16, less one). */
	private static final int REMAP_REACH = 15;
	/** How long a frame may spend mapping changed chunks again (after the first). */
	private static final long REMAP_BUDGET_NANOS = 500_000;

	private WaterColumns() {
	}

	/** Once a frame, before the lighting pass: refreshes the next band of rows. */
	static void update() {
		Minecraft minecraft = Minecraft.getInstance();
		ClientLevel level = minecraft.level;
		if (level == null) {
			return;
		}
		create();
		minY = level.getMinY();
		seaFallback = level.dimensionType().skybox() == DimensionType.Skybox.OVERWORLD;
		Vec3 camera = minecraft.gameRenderer.mainCamera().position();
		WaterColumns.cameraX = camera.x;
		WaterColumns.cameraZ = camera.z;
		double previousY = cameraY;
		cameraY = camera.y;
		synchronized (POOL_FLOORS) {
			for (it.unimi.dsi.fastutil.longs.Long2IntMap.Entry entry : POOL_FLOORS.long2IntEntrySet()) {
				int floor = entry.getIntValue();
				if (previousY < floor + 1 != cameraY < floor + 1) {
					DIRTY_MARKS.incrementAndGet();
					synchronized (DIRTY) {
						DIRTY.add(entry.getLongKey());
					}
				}
			}
		}
		renderDistance = minecraft.options.getEffectiveRenderDistance();
		int cameraX = (int) Math.floor(camera.x);
		int cameraZ = (int) Math.floor(camera.z);
		if (level != lastLevel) {
			lastLevel = level;
			java.util.Arrays.fill(segmentKey, Long.MIN_VALUE);
			synchronized (POOL_FLOORS) {
				POOL_FLOORS.clear();
			}
		}
		epoch = DistantHeights.epoch() * 2 + (seaFallback ? 1 : 0);
		int windowX = cameraX - SIZE / 2;
		int firstRow = nextRow;
		// Never past the texture's last row (writing outside it ends the game without a Java error).
		int rows = Math.min(ROWS_PER_FRAME, SIZE - firstRow);
		nextRow = (nextRow + rows) % SIZE;
		// The band: columns outside the chunks mapped one by one (remapChangedChunks), which are past the loaded
		// chunks (Distant Horizons' heights, cheap) or past the chunks it follows. The chunks it follows are left
		// out: they're mapped when they change. Mapped here with the rest every frame, the ocean's columns (each
		// walked down through its water) made the band's cost swing with what lay under it, several times a
		// second: up to some 15 ms over the sea, a push and pull felt in the camera's motion.
		ByteBuffer data = MemoryUtil.memAlloc(SIZE * 8);
		try {
			BlockPos.MutableBlockPos pos = new BlockPos.MutableBlockPos();
			int seaY = level.getSeaLevel() - 1;
			// Unless the window starts on a chunk border, its first and last chunks share a run of columns, each
			// holding part of it, split where the window starts: the first chunk's part has slots of its own, and
			// the split is part of both keys.
			int split = Math.floorMod(windowX, 16);
			// The column holding the window's first x: the world x drops by SIZE there.
			int wrapColumn = Math.floorMod(windowX, SIZE);
			// Whether every chunk Sodium may draw is in reach of remapChangedChunks: then a run whose stored key still
			// matches can't have started being drawn since (that chunk would have been remapped, clearing its key),
			// and the chunk needn't even be looked up.
			boolean followsAll = renderDistance + 2 <= REMAP_REACH;
			for (int r = 0; r < rows; r++) {
				int row = firstRow + r;
				// The world z nearest the camera that falls on this row.
				int z = cameraZ - SIZE / 2 + Math.floorMod(row - (cameraZ - SIZE / 2), SIZE);
				int chunkZ = z >> 4;
				int spanStart = -1;
				int column = 0;
				while (column <= SIZE) {
					boolean skip = true;
					int x = 0;
					int run = 0;
					LevelChunk chunk = null;
					boolean rendered = false;
					if (column < SIZE) {
						// A run of columns in one chunk.
						x = windowX + Math.floorMod(column - windowX, SIZE);
						run = Math.min(16 - (x & 15), (column < wrapColumn ? wrapColumn : SIZE) - column);
						int chunkX = x >> 4;
						skip = followed(chunkX, chunkZ);
						if (!skip) {
							// Columns Sodium doesn't draw hold only Distant Horizons' heights: unchanged since this
							// row's part of the chunk was last written (same chunk, same heights), they're left as they
							// are. Encoded again every pass, they cost some 0.5 ms a frame.
							int segment = row * (SIZE / 16) + Math.floorMod(chunkX, SIZE / 16);
							long key = chunkKey(chunkX, chunkZ);
							if (split != 0 && (chunkX == windowX >> 4 || chunkX == (windowX + SIZE - 1) >> 4)) {
								key ^= (split + 1) * 0x9E3779B97F4A7C15L;
								if (chunkX == windowX >> 4) {
									segment = SIZE * (SIZE / 16) + row;
								}
							}
							int version = DistantHeights.version(chunkX, chunkZ);
							boolean unchanged = segmentKey[segment] == key && segmentVersion[segment] == version
									&& segmentEpoch[segment] == epoch;
							if (unchanged && followsAll) {
								skip = true;
							} else {
								chunk = level.getChunkSource().getChunk(chunkX, chunkZ, false);
								rendered = chunk != null && javaDraws(chunk, chunkX, chunkZ, seaY);
								if (rendered) {
									segmentKey[segment] = Long.MIN_VALUE; // Java's own water: always mapped
								} else if (unchanged) {
									skip = true;
								} else {
									segmentKey[segment] = key;
									segmentVersion[segment] = version;
									segmentEpoch[segment] = epoch;
								}
							}
						}
					}
					if (!skip) {
						if (spanStart < 0) {
							spanStart = column;
							data.clear();
						}
						for (int i = 0; i < run; i++) {
							encode(data, level, pos, x + i, z, chunk, rendered);
						}
						bandColumns += run;
						ChunkChanges.mark(x >> 4, chunkZ); // its terrain tops, which the light volume reads
					} else if (spanStart >= 0) {
						data.flip();
						RenderSystem.getDevice().createCommandEncoder().writeToTexture(texture, data, 0, 0, spanStart,
								row, column - spanStart, 1);
						spanStart = -1;
					}
					column += Math.max(run, 1);
				}
			}
		} finally {
			MemoryUtil.memFree(data);
		}
		FrameTimes.section(FrameTimes.Metric.WATER_COLUMNS);
		remapChangedChunks(level, cameraX >> 4, cameraZ >> 4);
		FrameTimes.section(FrameTimes.Metric.WATER_REMAP);
		if (FrameTimes.recording()) {
			int followedCount = 0;
			for (boolean drawn : drawnChunk) {
				followedCount += drawn ? 1 : 0;
			}
			FrameTimes.count(FrameTimes.Metric.BAND_COLUMNS, bandColumns);
			FrameTimes.count(FrameTimes.Metric.REMAPPED_CHUNKS, remapped);
			FrameTimes.count(FrameTimes.Metric.DIRTY_MARKS, DIRTY_MARKS.getAndSet(0));
			FrameTimes.count(FrameTimes.Metric.FOLLOWED_CHUNKS, followedCount);
		}
		bandColumns = 0;
		remapped = 0;
	}

	/**
	 * Per row of the map and chunk-wide run of its columns (16 columns): the world chunk last written there by the
	 * band from Distant Horizons' heights (Long.MIN_VALUE: none, or written otherwise since), with the heights'
	 * version for that chunk (DistantHeights.version) and the state they were read in ({@link #epoch}).
	 */
	private static final long[] segmentKey = new long[SIZE * (SIZE / 16) + SIZE];
	private static final int[] segmentVersion = new int[SIZE * (SIZE / 16) + SIZE];
	private static final int[] segmentEpoch = new int[SIZE * (SIZE / 16) + SIZE];
	/** Whether DH's heights can be read at all, and the dimension's sea fallback: a change rewrites every segment. */
	private static int epoch;
	private static Object lastLevel;

	static {
		java.util.Arrays.fill(segmentKey, Long.MIN_VALUE);
	}

	/** Counts for FrameTimes. */
	private static int bandColumns;
	private static int remapped;
	private static final java.util.concurrent.atomic.AtomicInteger DIRTY_MARKS = new java.util.concurrent.atomic.AtomicInteger();

	/** Whether the chunk is held back (just started being drawn; see {@link #heldUntil}). */
	private static boolean held(int chunkX, int chunkZ) {
		int index = Math.floorMod(chunkZ, 32) * 32 + Math.floorMod(chunkX, 32);
		return checkedChunk[index] == chunkKey(chunkX, chunkZ) && drawnChunk[index] && heldUntil[index] > frame;
	}

	private static long chunkKey(int chunkX, int chunkZ) {
		return ((long) chunkX << 32) ^ (chunkZ & 0xFFFFFFFFL);
	}

	/**
	 * Per chunk of the map: what was last written for it while it was held back ({@link #heldUntil}), and for
	 * which chunk. The hold ends with its flags put right in this copy and written again, outside the remap's
	 * budget: ended by mapping the chunk again, nearest first within the budget, a chunk at the edge of the
	 * drawn ones stayed held for many seconds while the camera flew (there was always nearer work), its water
	 * given way to Distant Horizons' picture, which has none inside the loaded chunks: dark squares on the
	 * water that followed the camera.
	 */
	private static final ByteBuffer[] heldData = new ByteBuffer[32 * 32];
	private static final long[] heldKey = new long[32 * 32];

	static {
		java.util.Arrays.fill(heldKey, Long.MIN_VALUE);
	}

	private static void keepHeld(int index, long key, ByteBuffer data) {
		if (heldUntil[index] <= frame) {
			heldKey[index] = Long.MIN_VALUE;
			return;
		}
		if (heldData[index] == null) {
			heldData[index] = MemoryUtil.memAlloc(16 * 16 * 8);
		}
		ByteBuffer copy = heldData[index];
		copy.clear();
		ByteBuffer source = data.duplicate();
		source.clear().limit(16 * 16 * 8);
		copy.put(source);
		copy.flip();
		heldKey[index] = key;
	}

	/** Ends the holds that are due: each held chunk's copy written again with its texels' flags at 1 (drawn). */
	private static void releaseHolds() {
		for (int index = 0; index < 32 * 32; index++) {
			if (heldUntil[index] == 0 || heldUntil[index] > frame || heldKey[index] != checkedChunk[index]
					|| heldKey[index] == Long.MIN_VALUE || !drawnChunk[index]) {
				continue;
			}
			ByteBuffer copy = heldData[index];
			for (int texel = 0; texel < 16 * 16; texel++) {
				int at = texel * 8 + 6;
				short alpha = copy.getShort(at);
				if ((alpha & 3) == 2) {
					copy.putShort(at, (short) ((alpha & ~3) | 1));
				}
			}
			long key = heldKey[index];
			int cx = (int) (key >> 32);
			int cz = (int) key;
			copy.rewind();
			RenderSystem.getDevice().createCommandEncoder().writeToTexture(texture, copy, 0, 0,
					Math.floorMod(cx * 16, SIZE), Math.floorMod(cz * 16, SIZE), 16, 16);
			heldUntil[index] = 0;
			heldKey[index] = Long.MIN_VALUE;
		}
	}

	/**
	 * Whether the chunk is one {@link #remapChangedChunks} follows and maps itself (drawn by Sodium, checked
	 * since it came into reach): the band leaves it alone.
	 */
	private static boolean followed(int chunkX, int chunkZ) {
		// Only within the reach remapChangedChunks follows: a chunk that left it still drawn (flying off faster
		// than the remap's budget got round to the chunk's last change, when Sodium stopped drawing it) kept its
		// record, and the band left it alone for good, mapped as Java's water that nothing drew any more.
		// Distant Horizons' water there was taken for the ground under it: dark squares left behind on the sea.
		if (Math.max(Math.abs(chunkX - followedCenterX), Math.abs(chunkZ - followedCenterZ)) > followedReach) {
			return false;
		}
		int index = Math.floorMod(chunkZ, 32) * 32 + Math.floorMod(chunkX, 32);
		return checkedChunk[index] == chunkKey(chunkX, chunkZ) && drawnChunk[index];
	}

	/** The chunk remapChangedChunks last followed the chunks around, and how far (chunks). */
	private static int followedCenterX;
	private static int followedCenterZ;
	private static int followedReach = -1;

	/** Chunks whose blocks or light changed since they were last mapped (LevelExtractorMixin). */
	private static final it.unimi.dsi.fastutil.longs.LongOpenHashSet DIRTY = new it.unimi.dsi.fastutil.longs.LongOpenHashSet();
	/** Per chunk of the map: due to be mapped again (a change in it, from DIRTY). */
	private static final boolean[] dirtyChunk = new boolean[32 * 32];

	/** A block or the light changed in the chunk (Minecraft marking it for a rebuild): it's mapped again. */
	public static void markDirty(int chunkX, int chunkZ) {
		DIRTY_MARKS.incrementAndGet();
		synchronized (DIRTY) {
			DIRTY.add(chunkKey(chunkX, chunkZ));
		}
	}

	/**
	 * Maps again the chunks around the render distance whose drawn state changed, whose hold has just ended, or
	 * whose blocks or light changed: nearest first, for at most {@link #REMAP_BUDGET_NANOS} a frame (a new row
	 * of chunks comes into reach as the camera crosses a chunk border, a burst of them at once).
	 */
	private static void remapChangedChunks(ClientLevel level, int cameraChunkX, int cameraChunkZ) {
		frame++;
		releaseHolds();
		synchronized (DIRTY) {
			for (it.unimi.dsi.fastutil.longs.LongIterator it = DIRTY.iterator(); it.hasNext();) {
				long key = it.nextLong();
				int cx = (int) (key >> 32);
				int cz = (int) key;
				int index = Math.floorMod(cz, 32) * 32 + Math.floorMod(cx, 32);
				if (checkedChunk[index] == key) {
					dirtyChunk[index] = true;
				}
			}
			DIRTY.clear();
		}
		int reach = Math.min(renderDistance + 2, REMAP_REACH);
		followedCenterX = cameraChunkX;
		followedCenterZ = cameraChunkZ;
		followedReach = reach;
		int seaY = level.getSeaLevel() - 1;
		long start = System.nanoTime();
		boolean mappedOne = false;
		ByteBuffer data = null;
		BlockPos.MutableBlockPos pos = new BlockPos.MutableBlockPos();
		try {
			for (int ring = 0; ring <= reach; ring++) {
				for (int dz = -ring; dz <= ring; dz++) {
					int step = dz == -ring || dz == ring ? 1 : 2 * ring;
					for (int dx = -ring; dx <= ring; dx += Math.max(step, 1)) {
						int cx = cameraChunkX + dx;
						int cz = cameraChunkZ + dz;
						int index = Math.floorMod(cz, 32) * 32 + Math.floorMod(cx, 32);
						long key = chunkKey(cx, cz);
						LevelChunk loaded = level.getChunkSource().getChunk(cx, cz, false);
						boolean drawn = loaded != null && javaDraws(loaded, cx, cz, seaY);
						boolean surface = loaded != null && sodiumDraws(cx, surfaceY(loaded, seaY), cz);
						boolean holdEnds = checkedChunk[index] == key && drawn && heldUntil[index] != 0
								&& heldUntil[index] <= frame;
						boolean dirty = checkedChunk[index] == key && dirtyChunk[index];
						if (checkedChunk[index] == key && drawnChunk[index] == drawn && surfaceChunk[index] == surface
								&& !holdEnds && !dirty) {
							continue;
						}
						// Past the budget only the chunks Sodium no longer draws, cheap to map (no walk through
						// their blocks): left for later behind the nearer chunks' changes, a chunk the camera
						// was leaving stayed mapped as Java's water for seconds after Sodium stopped drawing it,
						// and Distant Horizons' water there was taken for the ground under it: dark squares
						// trailing behind the camera. The rest are looked at again next frame.
						if (drawn && mappedOne && System.nanoTime() - start > REMAP_BUDGET_NANOS) {
							continue;
						}
						boolean first = checkedChunk[index] != key;
						if (drawn && surface && !holdEnds && (first || !surfaceChunk[index])) {
							heldUntil[index] = frame + HOLD_FRAMES;
						}
						checkedChunk[index] = key;
						drawnChunk[index] = drawn;
						surfaceChunk[index] = surface;
						dirtyChunk[index] = false;
						if (holdEnds || !drawn) {
							heldUntil[index] = 0;
						}
						if (first && !drawn) {
							continue; // newly in reach and not drawn: the row band has it as it is
						}
						if (data == null) {
							data = MemoryUtil.memAlloc(16 * 16 * 8);
						}
						data.clear();
						boolean rendered = loaded != null && drawn;
						for (int z = cz * 16; z < cz * 16 + 16; z++) {
							for (int x = cx * 16; x < cx * 16 + 16; x++) {
								encode(data, level, pos, x, z, loaded, rendered);
							}
						}
						data.flip();
						RenderSystem.getDevice().createCommandEncoder().writeToTexture(texture, data, 0, 0,
								Math.floorMod(cx * 16, SIZE), Math.floorMod(cz * 16, SIZE), 16, 16);
						keepHeld(index, key, data);
						mappedOne = true;
						remapped++;
						ChunkChanges.mark(cx, cz); // its terrain tops, which the light volume reads
						// Written here: if the band takes the chunk over again, it writes it afresh.
						for (int r = 0; r < 16; r++) {
							segmentKey[Math.floorMod(cz * 16 + r, SIZE) * (SIZE / 16) + Math.floorMod(cx, SIZE / 16)] =
									Long.MIN_VALUE;
						}
					}
				}
			}
		} finally {
			if (data != null) {
				MemoryUtil.memFree(data);
			}
		}
	}

	/** Each column's terrain top above the level's floor, as last mapped (0 unknown), by wrapped position. */
	private static final short[] TERRAIN_TOP = new short[SIZE * SIZE];

	/**
	 * The world y of the first block above the column's terrain: the highest motion-blocking block, leaves aside,
	 * and below any water on it (the height map counts water, and the sea's floor under it would count as
	 * under the surface: no sun on the sea bed). Integer.MIN_VALUE when the column isn't mapped.
	 */
	static int terrainTop(int x, int z) {
		int top = TERRAIN_TOP[Math.floorMod(x, SIZE) + Math.floorMod(z, SIZE) * SIZE];
		return top == 0 ? Integer.MIN_VALUE : top + minY;
	}

	private static int terrainTopOf(LevelChunk chunk, BlockPos.MutableBlockPos pos, int x, int z) {
		if (!chunk.hasPrimedHeightmap(Heightmap.Types.MOTION_BLOCKING_NO_LEAVES)) {
			return 0;
		}
		int top = chunk.getHeight(Heightmap.Types.MOTION_BLOCKING_NO_LEAVES, x & 15, z & 15);
		// Not a build floating over open air: what's under it isn't in a cave (the lake under the waterfall
		// pillar lost its sun and sky).
		for (int i = 0; i < 4; i++) {
			int beneath = belowFloatingBuild(chunk, pos, x, z, top, true);
			if (beneath == Integer.MIN_VALUE) {
				break;
			}
			top = beneath;
		}
		pos.set(x, top - 1, z);
		while (top > minY && !chunk.getFluidState(pos).isEmpty()) {
			top--;
			pos.setY(top - 1);
		}
		return Math.max(0, Math.min(top - minY, 0x3FFF));
	}

	/**
	 * One texel, 16 bits a channel: r the surface height × 16 above the level's floor (0 when there's no
	 * water); g the lowest water block's y above the floor (low 12 bits) and the sky light reaching the water
	 * (high 4); b the height of the underside of the first ledge under the surface with water beneath it (0
	 * for none; low 12 bits) and the sky light of the water just under it (high 4); a 1 where the column's
	 * chunk is drawn by Sodium (else any water is Distant Horizons' seabed under the sea, see below), 2 while
	 * that chunk is held back after it first appears ({@link #heldUntil}) (low 2 bits), and the column's terrain top
	 * above the floor (the rest).
	 */
	private static boolean falling(FluidState fluid) {
		return fluid.hasProperty(net.minecraft.world.level.material.FlowingFluid.FALLING)
				&& fluid.getValue(net.minecraft.world.level.material.FlowingFluid.FALLING);
	}

	/** For the script's probe: the column as the map encodes it (drawn by Sodium assumed), and the floating-build search. */
	public static String describe(ClientLevel level, int x, int z) {
		LevelChunk chunk = level.getChunkSource().getChunk(x >> 4, z >> 4, false);
		if (chunk == null) {
			return "not loaded";
		}
		minY = level.getMinY();
		ByteBuffer data = ByteBuffer.allocate(8).order(java.nio.ByteOrder.nativeOrder());
		BlockPos.MutableBlockPos pos = new BlockPos.MutableBlockPos();
		encode(data, level, pos, x, z, chunk, true);
		int top = chunk.getHeight(Heightmap.Types.MOTION_BLOCKING, x & 15, z & 15);
		int open = belowFloatingBuild(chunk, pos, x, z, top, false);
		return "surface " + (data.getShort(0) & 0xFFFF) / 16f + "+minY bottom " + (data.getShort(2) & 0xFFF) + " sky "
				+ ((data.getShort(2) & 0xFFFF) >> 12) + " roof " + (data.getShort(4) & 0xFFF) + " terrainTop "
				+ ((data.getShort(6) & 0xFFFF) >> 2) + " (minY " + minY + ") mbTop " + top + " belowBuild " + open;
	}

	/** The thickest build a column's search looks through for open air under it. */
	private static final int BUILD_THICKNESS = 64;
	/** How far down open air under a build is followed. */
	private static final int OPEN_AIR_DEPTH = 256;
	/**
	 * Sky light at or above which the air under a build is open to the sky from the side, not a cave (whose air
	 * gets next to none). Minecraft's sky light falls by one a block in from a build's edge.
	 */
	private static final int OPEN_SKY_LIGHT = 8;

	/**
	 * Under the build that tops a column (topBlock: its top block's y), past it and the air under it: the y of the
	 * first block that isn't air below that air, water included. Integer.MIN_VALUE when there's no air under the
	 * build within {@link #BUILD_THICKNESS}, none ends within {@link #OPEN_AIR_DEPTH}, or (openSky) the air is dark,
	 * shut in like a cave's rather than open to the sky from the side.
	 */
	private static int belowFloatingBuild(LevelChunk chunk, BlockPos.MutableBlockPos pos, int x, int z, int topBlock,
			boolean openSky) {
		int y = topBlock;
		int floor = Math.max(minY, topBlock - BUILD_THICKNESS);
		pos.set(x, y, z);
		while (y > floor && !chunk.getBlockState(pos).isAir()) {
			pos.setY(--y);
		}
		if (y <= floor || y == topBlock
				|| openSky && chunk.getLevel().getBrightness(LightLayer.SKY, pos) < OPEN_SKY_LIGHT) {
			return Integer.MIN_VALUE;
		}
		int bottom = Math.max(minY, y - OPEN_AIR_DEPTH);
		while (y > bottom && chunk.getBlockState(pos).isAir()) {
			pos.setY(--y);
		}
		return y > bottom ? y : Integer.MIN_VALUE;
	}

	/**
	 * @param chunk the column's chunk, or null where it isn't loaded
	 * @param rendered whether Sodium draws it (sodiumDraws at the sea's level): only those are Java's water.
	 *            Minecraft keeps a ring of chunks loaded past those it renders, where Distant Horizons draws the
	 *            water instead; mapped as Java's, DH's water there was taken for ground under Java's water (a
	 *            dark band beyond the chunk border).
	 */
	private static void encode(ByteBuffer data, ClientLevel level, BlockPos.MutableBlockPos pos, int x, int z,
			LevelChunk chunk, boolean rendered) {
		int surface = 0;
		int bottom = 0;
		int sky = 0;
		int roof = 0;
		int skyBelow = 0;
		if (rendered) {
			// MOTION_BLOCKING counts fluids, so the block under it is the top water block if there is one.
			int top = chunk.getHeight(Heightmap.Types.MOTION_BLOCKING, x & 15, z & 15);
			pos.set(x, top, z);
			FluidState fluid = chunk.getFluidState(pos);
			// Under an overhang (a ledge, a lily pad's block, a tree over the shore) the top block is solid and
			// the water lies below it: look down a little way for it, so water in the shade counts as water (it
			// was left to the water pass's unshadowed estimate and came out bright blue).
			boolean covered = false;
			for (int below = 1; below <= UNDER_COVER && !fluid.is(FluidTags.WATER) && top - below > minY; below++) {
				pos.setY(top - below);
				FluidState under = chunk.getFluidState(pos);
				if (under.is(FluidTags.WATER)) {
					top -= below;
					fluid = under;
					covered = true;
				}
			}
			if (!fluid.is(FluidTags.WATER)) {
				// A build high over the water (a platform, a pillar, a closed box) is the column's top block, with
				// the water too far below it for the look above: the column had no water, and the lake under it
				// was shaded as dry ground (its haze black, the view's path through it cut short: what lay behind
				// showed through in its own colours), in hard-edged patches the build's shape. Past the build and
				// the air under it, layer by layer, the water is water, however dark the air over it.
				int block = top;
				for (int i = 0; i < 6; i++) {
					int beneath = belowFloatingBuild(chunk, pos, x, z, block, false);
					if (beneath == Integer.MIN_VALUE) {
						break;
					}
					pos.setY(beneath);
					FluidState under = chunk.getFluidState(pos);
					if (under.is(FluidTags.WATER)) {
						top = beneath;
						fluid = under;
						break;
					}
					// A slab or platform lying on the water under the build: the water just below it is the lake
					// under cover (as under an overhang, above). Without this the search stopped on the platform,
					// went on down through the water as if through a build, and found none: the lake's bed under the
					// platform was lit as dry ground, a dark square the platform's shape.
					int covering = Integer.MIN_VALUE;
					for (int below = 1; below <= UNDER_COVER && beneath - below > minY; below++) {
						pos.setY(beneath - below);
						FluidState cover = chunk.getFluidState(pos);
						if (cover.is(FluidTags.WATER)) {
							covering = beneath - below;
							fluid = cover;
							break;
						}
						if (chunk.getBlockState(pos).isAir()) {
							break;
						}
					}
					if (covering != Integer.MIN_VALUE) {
						top = covering;
						covered = true;
						break;
					}
					block = beneath;
				}
			}
			// A waterfall pouring into a lake is one unbroken run of water with it: the top of the water spilling
			// over the cliff was taken for the lake's surface, and everything under the waterfall for water that
			// deep (a dark strip through the lake, the waterfall's width). Where the run has falling water, the
			// surface is the first still water under it, where the stream lands; the waterfall's own faces are
			// the water pass's (waterExit). Falling water that never reaches still water keeps its top.
			if (fluid.is(FluidTags.WATER)) {
				boolean sawFalling = falling(fluid);
				for (int y = top - 1; y > top - 2 * MAX_DEPTH && y > minY; y--) {
					pos.setY(y);
					FluidState under = chunk.getFluidState(pos);
					if (!under.is(FluidTags.WATER)) {
						// The falling water lands on a ledge (the shore's overhang) with the lake under it: the
						// lake is the surface, under cover (one column stayed mapped from the cliff's top: a
						// line of deep water through the lake).
						if (sawFalling) {
							for (int ledge = y - 1; ledge > y - LEDGE_THICKNESS && ledge > minY; ledge--) {
								pos.setY(ledge);
								FluidState lake = chunk.getFluidState(pos);
								if (lake.is(FluidTags.WATER)) {
									top = ledge;
									fluid = lake;
									covered = true;
									break;
								}
								if (chunk.getBlockState(pos).isAir()) {
									break;
								}
							}
						}
						break;
					}
					if (falling(under)) {
						sawFalling = true;
					} else if (sawFalling) {
						top = y;
						fluid = under;
						covered = false;
						break;
					}
				}
			}
			// A pool on a build floating over a lake (the source of waterfalls pouring off it): the pool was the
			// column's water and the lake under the build went unmapped, its floor lit as dry ground (a bright,
			// hard-edged patch the pool's shape on the lake's bed). Seen from under the build the lake is the
			// water: mapped instead while the camera is below the pool's floor.
			if (fluid.is(FluidTags.WATER) && !covered) {
				int floor = top - 1;
				pos.setY(floor);
				while (floor > top - MAX_DEPTH && floor > minY && chunk.getFluidState(pos).is(FluidTags.WATER)) {
					pos.setY(--floor);
				}
				if (!chunk.getBlockState(pos).isAir()) {
					int beneath = belowFloatingBuild(chunk, pos, x, z, floor, false);
					if (beneath != Integer.MIN_VALUE) {
						pos.setY(beneath);
						FluidState lake = chunk.getFluidState(pos);
						if (lake.is(FluidTags.WATER)) {
							long key = chunkKey(x >> 4, z >> 4);
							synchronized (POOL_FLOORS) {
								POOL_FLOORS.put(key, Math.max(floor, POOL_FLOORS.getOrDefault(key, Integer.MIN_VALUE)));
							}
							if (cameraY < floor + 1) {
								top = beneath;
								fluid = lake;
							}
						}
					}
				}
			}
			pos.setY(top);
			if (fluid.is(FluidTags.WATER)) {
				// Under cover the water fills its block up to the block above (the ledge's underside is in it).
				float height = covered ? 1f : fluid.getHeight(level, pos);
				// Down to the lowest water under it, through solid blocks in the water (a ledge under the surface
				// has water beneath it, seen from the side: it was left out and shaded as open water, bright
				// blue). Air ends the body: a cave under a lake isn't under its water.
				int y = top;
				int lowest = top - MAX_DEPTH;
				int solidRun = 0;
				for (int below = top - 1; below > lowest && below > minY && solidRun < LEDGE_THICKNESS; below--) {
					pos.setY(below);
					if (chunk.getFluidState(pos).is(FluidTags.WATER)) {
						if (solidRun > 0 && roof == 0) {
							// The first submerged ledge: the water under it sees the sky only from the side.
							roof = below + 1 - minY; // the ledge's underside
							skyBelow = level.getBrightness(LightLayer.SKY, pos);
						}
						y = below;
						solidRun = 0;
					} else if (chunk.getBlockState(pos).isAir()) {
						break;
					} else {
						solidRun++;
					}
				}
				surface = Math.max(1, Math.round((top + height - minY) * 16f));
				bottom = y - minY;
				// The sky light reaching the water: over open water the light above it; under cover the water
				// block's own, which is what spreads in from the side (the shader dims the water's ambient by it).
				pos.setY(covered ? top : top + 1);
				sky = level.getBrightness(LightLayer.SKY, pos);
				any = true;
			}
		} else if (seaFallback) {
			// Not loaded: past the loaded chunks' edge, where Distant Horizons draws the terrain. The view from
			// the near water runs on under the surface past that edge to DH's ground, which with no water mapped
			// here wasn't dimmed by the water above it (nor did the fog grid hold water there): the water pass
			// shaded it as deep water, a blue wall hanging under the chunk border. DH's seabed, where it lies
			// under the sea, has water above it up to the sea's surface (as the lighting pass assumes for DH's
			// own water).
			int ground = DistantHeights.topAt(x, z);
			int seaLevel = level.getSeaLevel();
			if (ground != Integer.MIN_VALUE && ground < seaLevel - 1) {
				surface = Math.max(1, Math.round((seaLevel - 1 + 8f / 9f - minY) * 16f));
				// Well below the ground: DH's heights are one column per 8 x 8 cell, and its ground elsewhere in
				// the cell lies lower; from the cell's height, those pixels fell outside the water and showed
				// as flickering blue specks between the near seagrass.
				bottom = Math.max(0, ground - MAX_DEPTH / 2 - minY);
				sky = 15;
				any = true;
			}
		}
		// The terrain's top in the column above the level's floor (0 unknown): what lies below it is under the
		// surface, for the cave check (deferred.fsh, LightVolume).
		int terrainTop = rendered ? terrainTopOf(chunk, pos, x, z) : 0;
		TERRAIN_TOP[Math.floorMod(x, SIZE) + Math.floorMod(z, SIZE) * SIZE] = (short) terrainTop;
		int flag = !rendered ? 0 : held(x >> 4, z >> 4) ? 2 : 1;
		data.putShort((short) surface).putShort((short) ((bottom & 0xFFF) | (sky << 12)))
				.putShort((short) ((roof & 0xFFF) | (skyBelow << 12)))
				.putShort((short) (flag | (terrainTop << 2)));
	}

	/**
	 * Whether Sodium draws the chunk's section at block height y: built, and within its render distance as its
	 * occlusion culler measures it (OcclusionCuller: the section's box, a block wider each way, nearer
	 * horizontally than the render distance × 16 blocks). It builds the square around the camera but draws a
	 * circle: built alone, the corners' chunks counted as Java's water though only DH's was drawn there, and
	 * DH's water in them was shaded as ground (unlit squares along the chunk border).
	 */
	private static boolean sodiumDraws(int chunkX, int y, int chunkZ) {
		SodiumWorldRenderer renderer = SodiumWorldRenderer.instanceNullable();
		if (renderer == null) {
			return true;
		}
		double dx = nearestToZero(chunkX * 16 - 1 - cameraX, chunkX * 16 + 17 - cameraX);
		double dz = nearestToZero(chunkZ * 16 - 1 - cameraZ, chunkZ * 16 + 17 - cameraZ);
		double radius = renderDistance * 16.0;
		return dx * dx + dz * dz < radius * radius && renderer.isSectionReady(chunkX, y >> 4, chunkZ);
	}

	/**
	 * Whether Sodium draws the chunk: its section at the sea's level, or the one at its surface (at its centre).
	 * The sea level's alone missed chunks whose ground there is buried: Sodium never builds a section no view
	 * reaches, and the water above it (a lake or a river above the sea, a pool on a hill) went unmapped, shaded
	 * by the water pass's estimate instead of the lighting pass's (a row of chunks of a pool came out dimmer and
	 * bluer than the rest). Chunks loaded past the drawn ones, Distant Horizons' there, have neither built.
	 */
	private static boolean javaDraws(LevelChunk chunk, int chunkX, int chunkZ, int seaY) {
		return sodiumDraws(chunkX, seaY, chunkZ) || sodiumDraws(chunkX, surfaceY(chunk, seaY), chunkZ);
	}

	/** The height of the chunk's top block at its centre (its surface, trees and all), else the sea's. */
	private static int surfaceY(LevelChunk chunk, int seaY) {
		if (!chunk.hasPrimedHeightmap(Heightmap.Types.WORLD_SURFACE)) {
			return seaY;
		}
		return Math.max(chunk.getHeight(Heightmap.Types.WORLD_SURFACE, 8, 8) - 1, chunk.getMinY());
	}

	/** The point of [low, high] nearest zero. */
	private static double nearestToZero(double low, double high) {
		return low > 0 ? low : high < 0 ? high : 0;
	}

	private static void create() {
		if (texture != null) {
			return;
		}
		GpuDevice device = RenderSystem.getDevice();
		texture = device.createTexture(() -> "Bedrock Visuals water columns",
				GpuTexture.USAGE_TEXTURE_BINDING | GpuTexture.USAGE_COPY_DST, GpuFormat.RGBA16_UNORM, SIZE, SIZE, 1, 1);
		ByteBuffer empty = MemoryUtil.memCalloc(SIZE * SIZE * 8);
		try {
			device.createCommandEncoder().writeToTexture(texture, empty, 0, 0, 0, 0, SIZE, SIZE);
		} finally {
			MemoryUtil.memFree(empty);
		}
		view = device.createTextureView(texture);
	}

	/** The map, or null before the first frame in a level. */
	static GpuTextureView view() {
		return view;
	}

	/**
	 * One vec4 for LightingData: the camera's world x and z modulo the map's size (with their fractions), the
	 * camera's height above the level's floor, and 1 when the map is there.
	 */
	static void write(Std140Builder builder) {
		Vec3 camera = Minecraft.getInstance().gameRenderer.mainCamera().position();
		builder.putVec4(wrap(camera.x), (float) (camera.y - minY), wrap(camera.z), view != null ? 1 : 0);
	}

	private static float wrap(double value) {
		double floor = Math.floor(value);
		return (float) (Math.floorMod((long) floor, SIZE) + (value - floor));
	}

	public static String status() {
		return view == null ? "no map yet" : any ? "water mapped" : "no water nearby";
	}
}
