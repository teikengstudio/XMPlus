package teikengstudio.xmplus.background

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/** One hash channel per engine; Activity detachment never stops its jobs. */
internal class MediaHashChannel(messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "teikengstudio.xmplus/hash")
    private val jobs = ConcurrentHashMap<String, AtomicBoolean>()
    private val workers = Executors.newFixedThreadPool(2)
    private val main = Handler(Looper.getMainLooper())

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<String>("id")
        if (id == null) {
            result.error("media_hash", "Missing hash job ID", null)
        } else if (call.method == "cancel") {
            jobs[id]?.set(true)
            result.success(null)
        } else if (call.method == "file" || call.method == "bytes") {
            val cancelled = AtomicBoolean(false)
            jobs[id] = cancelled
            workers.execute {
                try {
                    val digest = MessageDigest.getInstance("SHA-256")
                    if (call.method == "file") {
                        val file = File(requireNotNull(call.argument<String>("path")))
                        require(file.isAbsolute && file.isFile) { "Hash source must be a file" }
                        FileInputStream(file).use { input ->
                            val buffer = ByteArray(64 * 1024)
                            while (true) {
                                check(!cancelled.get()) { "Hash cancelled" }
                                val count = input.read(buffer)
                                if (count < 0) break
                                digest.update(buffer, 0, count)
                            }
                        }
                    } else {
                        val bytes = requireNotNull(call.argument<ByteArray>("bytes"))
                        require(bytes.size <= 1024 * 1024) { "Hash block exceeds one MiB" }
                        check(!cancelled.get()) { "Hash cancelled" }
                        digest.update(bytes)
                    }
                    check(!cancelled.get()) { "Hash cancelled" }
                    val value = digest.digest().joinToString("") { "%02x".format(it.toInt() and 255) }
                    main.post { if (!workers.isShutdown) result.success(value) }
                } catch (error: Exception) {
                    main.post { if (!workers.isShutdown) result.error("media_hash", error.message, null) }
                } finally {
                    jobs.remove(id)
                }
            }
        } else {
            result.notImplemented()
        }
    }

    fun close() {
        channel.setMethodCallHandler(null)
        for (cancelled in jobs.values) cancelled.set(true)
        // Drain cancelled jobs so their file handles close before workers exit.
        workers.shutdown()
    }
}
