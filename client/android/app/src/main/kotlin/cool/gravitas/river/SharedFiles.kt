package cool.gravitas.river

import android.content.ClipboardManager
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.Parcelable
import android.provider.OpenableColumns
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors

internal object SharedFiles {
    private const val maxFiles = 8
    private const val maxBytes = 32 * 1024 * 1024
    private val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    fun isShare(intent: Intent?) =
        intent?.action == Intent.ACTION_SEND || intent?.action == Intent.ACTION_SEND_MULTIPLE

    @Suppress("DEPRECATION")
    fun fromIntent(intent: Intent): List<Uri> {
        val uris = linkedSetOf<Uri>()
        intent.clipData?.let { clip ->
            require(clip.itemCount <= maxFiles) { "Choose up to eight files." }
            for (i in 0 until clip.itemCount) clip.getItemAt(i).uri?.let(uris::add)
        }
        if (intent.action == Intent.ACTION_SEND) {
            (intent.getParcelableExtra<Parcelable>(Intent.EXTRA_STREAM) as? Uri)?.let(uris::add)
        } else {
            val streams = intent.getParcelableArrayListExtra<Parcelable>(Intent.EXTRA_STREAM)
            require((streams?.size ?: 0) <= maxFiles) { "Choose up to eight files." }
            streams?.filterIsInstance<Uri>()?.let(uris::addAll)
        }
        return uris.toList()
    }

    fun fromClipboard(context: Context): List<Uri> {
        val clip = context.getSystemService(ClipboardManager::class.java)?.primaryClip ?: return emptyList()
        require(clip.itemCount <= maxFiles) { "Choose up to eight files." }
        return (0 until clip.itemCount).mapNotNull { i ->
            val item = clip.getItemAt(i)
            item.uri?.takeIf { it.scheme == ContentResolver.SCHEME_CONTENT &&
                item.text == null && item.htmlText == null }
        }.distinct()
    }

    fun read(context: Context, uris: List<Uri>, result: MethodChannel.Result) {
        if (uris.isEmpty()) {
            result.success(emptyList<Any>())
            return
        }
        io.execute {
            try {
                require(uris.size <= maxFiles) { "Choose up to eight files." }
                val resolver = context.contentResolver
                var remaining = maxBytes
                val files = uris.map { uri ->
                    // Resolve only provider streams explicitly granted by Android.
                    require(uri.scheme == ContentResolver.SCHEME_CONTENT && !uri.authority.isNullOrEmpty()) {
                        "This app did not provide a readable file."
                    }
                    require(context.checkUriPermission(uri, android.os.Process.myPid(), android.os.Process.myUid(),
                        Intent.FLAG_GRANT_READ_URI_PERMISSION) == android.content.pm.PackageManager.PERMISSION_GRANTED) {
                        "The other app did not grant access to this file."
                    }
                    val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                        ?.use { if (it.moveToFirst()) it.getString(0) else null } ?: "Attachment"
                    val mime = resolver.getType(uri)
                    val data = resolver.openInputStream(uri)?.use { input ->
                        val output = ByteArrayOutputStream()
                        val buffer = ByteArray(64 * 1024)
                        while (true) {
                            val read = input.read(buffer)
                            if (read < 0) break
                            remaining -= read
                            require(remaining >= 0) { "Choose files totaling up to 32 MiB." }
                            output.write(buffer, 0, read)
                        }
                        output.toByteArray()
                    } ?: error("The shared file could not be opened.")
                    require(data.isNotEmpty()) { "Choose a non-empty file." }
                    mapOf("name" to name.take(512), "mime" to mime, "bytes" to data)
                }
                main.post { result.success(files) }
            } catch (error: Exception) {
                main.post {
                    result.error("shared_files", if (error is IllegalArgumentException) error.message
                        else "River could not read the file from the other app.", null)
                }
            }
        }
    }
}
