package dev.bedrockvisuals.mixin.flashback;

import com.mojang.blaze3d.pipeline.RenderTarget;
import dev.bedrockvisuals.render.ExportOverscan;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyVariable;

/** The video takes the centre of the overscanned frame (ExportOverscan), at the size Flashback asked for. */
@Mixin(targets = "com.moulberry.flashback.exporting.SaveableFramebufferQueue", remap = false)
abstract class SaveableFramebufferQueueMixin {
	@ModifyVariable(method = "blitFlip", at = @At("HEAD"), argsOnly = true)
	private RenderTarget bedrockvisuals$cropOverscan(RenderTarget source) {
		return ExportOverscan.cropped(source);
	}
}
