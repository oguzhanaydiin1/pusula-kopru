package dev.oalabs.pusula_kopru

import android.app.Activity
import android.content.Intent
import com.google.mlkit.vision.documentscanner.GmsDocumentScannerOptions
import com.google.mlkit.vision.documentscanner.GmsDocumentScanning
import com.google.mlkit.vision.documentscanner.GmsDocumentScanningResult
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Belge tarama: Google Play hizmetlerinin belge tarayıcısı (kenar bulma, otomatik çekim, kırpma,
 * filtre). Kamera izni gerekmez. Sonuç uygulamanın önbelleğine PDF olarak kopyalanır.
 */
object DocScan {
    const val REQ = 4711
    private var pending: MethodChannel.Result? = null

    fun start(act: Activity?, result: MethodChannel.Result) {
        if (act == null) { result.success(mapOf("err" to "ekran")); return }
        pending?.success(mapOf("err" to "iptal"))
        pending = result
        val opts = GmsDocumentScannerOptions.Builder()
            .setGalleryImportAllowed(true)
            .setPageLimit(40)
            .setResultFormats(GmsDocumentScannerOptions.RESULT_FORMAT_PDF)
            .setScannerMode(GmsDocumentScannerOptions.SCANNER_MODE_FULL)
            .build()
        GmsDocumentScanning.getClient(opts).getStartScanIntent(act)
            .addOnSuccessListener { sender ->
                try {
                    act.startIntentSenderForResult(sender, REQ, null, 0, 0, 0)
                } catch (e: Exception) {
                    finish(mapOf("err" to "acilmadi"))
                }
            }
            .addOnFailureListener { finish(mapOf("err" to "yok")) }
    }

    fun onResult(act: Activity, requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQ) return false
        if (resultCode != Activity.RESULT_OK) { finish(mapOf("err" to "iptal")); return true }
        val res = GmsDocumentScanningResult.fromActivityResultIntent(data)
        val pdf = res?.pdf
        if (pdf == null) { finish(mapOf("err" to "bos")); return true }
        Thread {
            try {
                val dir = File(act.cacheDir, "tarama").apply { mkdirs() }
                dir.listFiles()?.forEach { if (System.currentTimeMillis() - it.lastModified() > 86_400_000L) it.delete() }
                val out = File(dir, "tarama-${System.currentTimeMillis()}.pdf")
                act.contentResolver.openInputStream(pdf.uri)!!.use { i -> out.outputStream().use { o -> i.copyTo(o) } }
                act.runOnUiThread { finish(mapOf("path" to out.absolutePath, "pages" to pdf.pageCount)) }
            } catch (e: Exception) {
                act.runOnUiThread { finish(mapOf("err" to "kopya")) }
            }
        }.start()
        return true
    }

    private fun finish(m: Map<String, Any?>) {
        val p = pending
        pending = null
        p?.success(m)
    }
}
