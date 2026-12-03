package dev.evvie.waylandcraft.bridge;

import org.jetbrains.annotations.Nullable;

public class WLCToplevel extends WLCAbstractWindow {
	
	@Nullable
	public String title;
	
	@Nullable
	public String appID;
	
	public boolean fullscreen = false;
	
	// Process id of the owning client, or -1 if unknown
	public int pid = -1;
	
	@Nullable
	public SurfaceGeometry restoreGeometry = null;
	
	public WLCToplevel(long handle, WLCSurface surface) {
		super(handle, surface);
	}
	
}
