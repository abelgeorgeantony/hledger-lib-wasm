// hledger-lib-wasm/js/storage.js

import { WASI, File, PreopenDirectory, OpenFile, ConsoleStdout } from "https://cdn.jsdelivr.net/npm/@bjorn3/browser_wasi_shim@0.4.2/dist/index.js";

// Internal state for the WASI environment
const virtualFiles = new Map();
const virtualDir = new PreopenDirectory("/", virtualFiles);

/**
 * The POSIX TZ string for a date's UTC offset in the browser, e.g. "UTC-5:30" for India. POSIX counts
 * offsets WEST of UTC, so the sign is the opposite of what people write.
 *
 * hledger's timeclock reader closes an unfinished session at the engine's "current local time". The
 * WASM engine has no time-zone database; without a TZ in its environment that clock is UTC, and every
 * running session in a non-UTC zone would be off by the zone's offset. The page's current offset is
 * handed over once, when the shared instance is created.
 */
export function posixTimeZone(date = new Date()) {
    const east = -date.getTimezoneOffset();        // minutes east of UTC
    if (!Number.isFinite(east) || east === 0) return "UTC";
    const abs = Math.abs(east);
    return `UTC${east > 0 ? "-" : "+"}${Math.floor(abs / 60)}:${String(abs % 60).padStart(2, "0")}`;
}

// Expose a function to configure and return the WASI environment
export function createWasiEnvironment() {
    const fds = [
        new OpenFile(new File([])),
        ConsoleStdout.lineBuffered(msg => console.log("[hledger-wasm]", msg)),
        ConsoleStdout.lineBuffered(msg => console.error("[hledger-wasm]", msg)),
        virtualDir,
    ];

    return new WASI([], [`TZ=${posixTimeZone()}`], fds, { debug: false });
}

// The external API for your user application
export const BridgeStorage = {
    setFile(path, content) {
        virtualFiles.set(path, new File(new TextEncoder().encode(content)));
    },

    getFile(path) {
        const file = virtualFiles.get(path);
        return file ? new TextDecoder().decode(file.data) : null;
    },

    deleteFile(path) {
        virtualFiles.delete(path);
    },

    clear() {
        virtualFiles.clear();
    },

    list() {
        return Array.from(virtualFiles.keys());
    }
};