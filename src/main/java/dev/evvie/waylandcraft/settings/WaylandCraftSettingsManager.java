package dev.evvie.waylandcraft.settings;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileReader;
import java.io.FileWriter;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.util.ArrayList;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

import com.google.gson.Gson;

import dev.evvie.waylandcraft.WaylandCraft;
import dev.evvie.waylandcraft.WaylandCraftCommon;
import net.minecraft.client.Minecraft;

public class WaylandCraftSettingsManager {
	
	private final WaylandCraft wlc;
	private final Gson gson = new Gson();
	
	private File settingsDir;
	private File keymapFile;
	private File settingsFile;
	
	private ArrayList<SettingResponder> responders = new ArrayList<SettingResponder>();
	
	public WaylandCraftSettingsManager(WaylandCraft wlc) {
		this.wlc = wlc;
		
		try {
			init();
		} catch(IOException e) {
			e.printStackTrace();
			throw new RuntimeException("Failed to read settings storage!");
		}
	}
	
	private void init() throws IOException {
		/* Ensure settings directory */
		settingsDir = new File(Minecraft.getInstance().gameDirectory, "waylandcraft");
		if(!settingsDir.exists()) {
			settingsDir.mkdir();
		}
		else if(!settingsDir.isDirectory()) {
			throw new IOException("Waylandcraft settings directory exists but is not a directory");
		}
		
		/* Ensure settings file */
		boolean createSettings = false;
		settingsFile = new File(settingsDir, "settings.json");
		if(!settingsFile.exists()) {
			settingsFile.createNewFile();
			createSettings = true;
		}
		else if(!settingsFile.isFile()) {
			throw new IOException("Waylandcraft settings.json exists but is not a file");
		}
		
		if(createSettings) {
			// Create default settings
			wlc.settings = new WaylandCraftSettings();
		}
		else {
			readSettings();
		}
		
		// Ensure the current settings format is written to disk (i.e. when the settings change across versions)
		writeSettings();
	}
	
	public void loadKeymap() {
		/* Read keymap override */
		keymapFile = new File(settingsDir, "keymap.txt");
		
		String keymap = tryReadKeymapFromFile();
		if(keymap == null) {
			keymap = tryReadKeymapFromSystem();
		}
		
		if(keymap != null) {
			if(!wlc.bridge.setKeymapFromStr(keymap)) {
				WaylandCraftCommon.LOGGER.error("Failed to load keymap!");
			}
		}
	}
	
	private String tryReadKeymapFromSystem() {
		// Try running xkbcli to get keymap. This runs on the render thread during startup, so it
		// must never block indefinitely (xkbcli can wait forever on a Wayland seat/keyboard that
		// never reports a keymap): stdin is closed, stderr is discarded and the call has a timeout.
		final long timeoutSeconds = 3;
		String keymap = null;
		Process process = null;
		try {
			process = new ProcessBuilder("xkbcli", "dump-keymap")
				.redirectInput(ProcessBuilder.Redirect.from(new File("/dev/null")))
				.redirectError(ProcessBuilder.Redirect.DISCARD)
				.start();
			
			final Process p = process;
			CompletableFuture<byte[]> output = CompletableFuture.supplyAsync(() -> {
				try {
					return p.getInputStream().readAllBytes();
				} catch(IOException e) {
					throw new UncheckedIOException(e);
				}
			});
			
			byte[] data = output.get(timeoutSeconds, TimeUnit.SECONDS);
			if(!process.waitFor(timeoutSeconds, TimeUnit.SECONDS)) {
				throw new TimeoutException("xkbcli did not exit");
			}
			
			int exitCode = process.exitValue();
			if(exitCode == 0) {
				keymap = new String(data);
			}
			else {
				WaylandCraftCommon.LOGGER.error("xkbcli exited with error " + exitCode);
			}
		} catch(TimeoutException e) {
			WaylandCraftCommon.LOGGER.error("xkbcli timed out after " + timeoutSeconds + "s, using default keymap. "
				+ "Put a keymap in keymap.txt in the settings directory to override.");
		} catch(IOException | ExecutionException | InterruptedException e) {
			WaylandCraftCommon.LOGGER.error("xkbcli invoke failed!", e);
			if(e instanceof InterruptedException) Thread.currentThread().interrupt();
		} finally {
			if(process != null) process.destroyForcibly();
		}
		if(keymap == null) {
			WaylandCraftCommon.LOGGER.error("Failed to dump keymap using xkbcli");
		}
		return keymap;
	}
	
	private String tryReadKeymapFromFile() {
		if(!(keymapFile.exists() && keymapFile.isFile())) return null;
		
		try {
			FileInputStream stream = new FileInputStream(keymapFile);
			byte[] data = stream.readAllBytes();
			String keymap = new String(data);
			stream.close();
			return keymap;
		} catch(IOException e) {
			WaylandCraftCommon.LOGGER.info("Error reading keymap file!", e);
			return null;
		}
	}
	
	public void readSettings() {
		try(FileReader reader = new FileReader(settingsFile)) {
			wlc.settings = gson.fromJson(reader, WaylandCraftSettings.class);
		} catch(IOException e) {
			e.printStackTrace();
		}
	}
	
	public void writeSettings() {
		String json = gson.toJson(wlc.settings, WaylandCraftSettings.class);
		try(FileWriter writer = new FileWriter(settingsFile)) {
			writer.write(json);
		} catch (IOException e) {
			e.printStackTrace();
		}
	}
	
	public void registerResponder(String setting, ISettingResponder responder) {
		if(responders.stream().anyMatch((r) -> r.impl == responder)) return;
		
		responders.add(new SettingResponder(setting, responder));
		responder.onChangeSetting(wlc.settings.getSettingAnyType(setting));
	}
	
	private void updateResponders(String setting, Object value) {
		for(SettingResponder r : responders) {
			r.maybeFire(setting, value);
		}
	}
	
	public void unregisterResponder(ISettingResponder responder) {
		responders.removeIf((r) -> r.impl == responder);
	}
	
	// Set an int setting and write it to file
	public void setIntSetting(String name, int value) {
		wlc.settings.setIntSetting(name, value);
		updateResponders(name, (Integer) value);
		writeSettings();
	}
	
	// Set a boolean setting and write it to file
	public void setBooleanSetting(String name, boolean value) {
		wlc.settings.setBooleanSetting(name, value);
		updateResponders(name, (Boolean) value);
		writeSettings();
	}
	
	// Set a text setting and write it to file
	public void setTextSetting(String name, String value) {
		wlc.settings.setTextSetting(name, value);
		updateResponders(name, value);
		writeSettings();
	}
	
	// Get an int setting
	public int getIntSetting(String name) {
		return wlc.settings.getIntSetting(name);
	}
	
	// Set a boolean setting
	public boolean getBooleanSetting(String name) {
		return wlc.settings.getBooleanSetting(name);
	}
	
	// Set a text setting
	public String getTextSetting(String name) {
		return wlc.settings.getTextSetting(name);
	}
	
	private static class SettingResponder {
		
		public final String settingName;
		public final ISettingResponder impl;
		
		public SettingResponder(String settingName, ISettingResponder impl) {
			this.settingName = settingName;
			this.impl = impl;
		}
		
		protected void maybeFire(String setting, Object value) {
			if(setting.equals(this.settingName)) {
				impl.onChangeSetting(value);
			}
		}
		
	}
	
}
