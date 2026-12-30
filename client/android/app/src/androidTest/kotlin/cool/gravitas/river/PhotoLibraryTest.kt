package cool.gravitas.river

import android.graphics.Bitmap
import android.provider.MediaStore.MediaColumns
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.filters.SdkSuppress
import androidx.test.platform.app.InstrumentationRegistry
import java.io.ByteArrayOutputStream
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@SdkSuppress(minSdkVersion = 29)
class PhotoLibraryTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val context = instrumentation.targetContext

    @Test fun publishesOriginalPhotosAndVideosWithoutReadAccess() {
        val image = ByteArrayOutputStream().apply {
            Bitmap.createBitmap(8, 8, Bitmap.Config.ARGB_8888)
                .compress(Bitmap.CompressFormat.PNG, 100, this)
        }.toByteArray()
        val movie = instrumentation.context.assets.open("river-media-test.mp4").use { it.readBytes() }
        val resolver = context.contentResolver
        for ((video, bytes) in listOf(false to image, true to movie)) {
            val uri = PhotoLibrary.save(context, bytes, video)
            try {
                assertArrayEquals(bytes, resolver.openInputStream(uri)!!.use { it.readBytes() })
                val columns = arrayOf(MediaColumns.RELATIVE_PATH, MediaColumns.MIME_TYPE, MediaColumns.IS_PENDING)
                resolver.query(uri, columns, null, null, null)!!.use { cursor ->
                    assertTrue(cursor.moveToFirst())
                    assertEquals(if (video) "Movies/River/" else "Pictures/River/", cursor.getString(0))
                    assertEquals(if (video) "video/mp4" else "image/png", cursor.getString(1))
                    assertEquals(0, cursor.getInt(2))
                }
            } finally {
                assertEquals(1, resolver.delete(uri, null, null))
            }
        }
    }

    @Test fun rejectsInvalidMedia() {
        for (video in listOf(false, true)) {
            val result = runCatching { PhotoLibrary.save(context, "not media".toByteArray(), video) }
            result.getOrNull()?.let { context.contentResolver.delete(it, null, null) }
            assertTrue(result.isFailure)
        }
    }
}
