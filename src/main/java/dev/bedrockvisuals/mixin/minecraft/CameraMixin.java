package dev.bedrockvisuals.mixin.minecraft;

import com.llamalad7.mixinextras.injector.ModifyExpressionValue;
import dev.bedrockvisuals.render.ExportOverscan;
import net.minecraft.client.Camera;
import net.minecraft.client.Minecraft;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;

/**
 * The field of view widened for an overscanned export (ExportOverscan), after Flashback's own (it wraps
 * calculateFov): the projection and the culling frustum both take it from here.
 */
@Mixin(Camera.class)
abstract class CameraMixin {
	@ModifyExpressionValue(method = "update", at = @At(value = "INVOKE",
			target = "Lnet/minecraft/client/Camera;calculateFov(F)F"))
	private float bedrockvisuals$widenForOverscan(float fov) {
		if (!ExportOverscan.active()) {
			return fov;
		}
		return ExportOverscan.widenFov(fov, Minecraft.getInstance().gameRenderer.mainRenderTarget().height);
	}
}
