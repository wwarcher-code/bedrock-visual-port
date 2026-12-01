package dev.bedrockvisuals.mixin.flashback;

import dev.bedrockvisuals.render.ExportOverscan;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/**
 * Flashback's export: overscan on while it runs (ExportOverscan), for perspective exports only (a cube map or
 * an equirectangular one has no edges to see past), and the frame rendered that much larger.
 */
@Mixin(targets = "com.moulberry.flashback.exporting.ExportJob", remap = false)
abstract class ExportJobMixin {
	@Inject(method = "run", at = @At("HEAD"))
	private void bedrockvisuals$startOverscan(CallbackInfo ci) {
		boolean perspective = false;
		try {
			Object settings = getClass().getMethod("getSettings").invoke(this);
			Object projection = settings.getClass().getMethod("projection").invoke(settings);
			perspective = "PERSPECTIVE".equals(((Enum<?>) projection).name());
		} catch (ReflectiveOperationException | RuntimeException e) {
			perspective = false;
		}
		ExportOverscan.setExporting(perspective);
	}

	@Inject(method = "run", at = @At("RETURN"))
	private void bedrockvisuals$endOverscan(CallbackInfo ci) {
		ExportOverscan.setExporting(false);
	}

	@Inject(method = "getWidth", at = @At("RETURN"), cancellable = true)
	private void bedrockvisuals$overscanWidth(CallbackInfoReturnable<Integer> cir) {
		int width = cir.getReturnValueI();
		cir.setReturnValue(width + 2 * ExportOverscan.marginX(width));
	}

	@Inject(method = "getHeight", at = @At("RETURN"), cancellable = true)
	private void bedrockvisuals$overscanHeight(CallbackInfoReturnable<Integer> cir) {
		int height = cir.getReturnValueI();
		cir.setReturnValue(height + 2 * ExportOverscan.marginY(height));
	}
}
