package dev.bedrockvisuals.mixin.flashback;

import dev.bedrockvisuals.render.ReplaySmoothing;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * Flashback's per-frame player positions in playback (ReplaySmoothing): skipped, so the player moves by its
 * ticks, interpolated between them as every other entity is.
 */
@Mixin(targets = "com.moulberry.flashback.visuals.AccurateEntityPositionHandler", remap = false)
abstract class AccurateEntityPositionHandlerMixin {
	@Inject(method = "apply", at = @At("HEAD"), cancellable = true)
	private static void bedrockvisuals$tickPositions(CallbackInfo ci) {
		if (ReplaySmoothing.enabled()) {
			ci.cancel();
		}
	}
}
