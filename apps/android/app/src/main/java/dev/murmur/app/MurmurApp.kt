package dev.murmur.app

import android.app.Application
import android.content.ComponentCallbacks2
import uniffi.murmur_ffi.MurmurMobileEngine
import java.io.File

/**
 * Process-wide singleton hosting one shared [MurmurMobileEngine] (with max 1 hot ASR model
 * in RAM ~40 MiB + tinylid ~7 MiB) shared across MainActivity, Voice IME, and Floating Bubble.
 */
class MurmurApp : Application() {
    lateinit var engine: MurmurMobileEngine
        private set

    override fun onCreate() {
        super.onCreate()
        val cacheDir = File(filesDir, "models").apply { mkdirs() }
        val dbFile = File(filesDir, "murmur.db")
        engine = MurmurMobileEngine(
            cacheDir = cacheDir.absolutePath,
            dbPath = dbFile.absolutePath,
            seedDir = null,
            maxLoadedModels = 1u,
            lowCpu = false,
            allowDownload = true,
        )
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW && ::engine.isInitialized) {
            engine.unloadModelsFromRam()
        }
    }
}
