package dev.oalabs.pusula_kopru

import android.app.Activity
import android.app.PendingIntent
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.os.Build
import android.os.Bundle
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.widget.Toast

/**
 * Hızlı ayarlar kutucuğu: "Panoyu gönder". Android panoyu yalnız öndeki uygulamaya okutur; bu yüzden
 * kutucuk görünmez, anlık bir ekran (PanoActivity) açar, o panoyu okuyup Köprü'ye verir ve kapanır.
 */
class PanoTile : TileService() {
    override fun onStartListening() {
        qsTile?.apply {
            label = NativeBridge.t(this@PanoTile, "Panoyu gönder", "Send clipboard")
            if (Build.VERSION.SDK_INT >= 29) subtitle = NativeBridge.t(this@PanoTile, "Pusula Köprü", "Pusula Köprü")
            icon = Icon.createWithResource(this@PanoTile, R.drawable.ic_stat_kopru)
            state = Tile.STATE_INACTIVE
            updateTile()
        }
    }

    override fun onClick() {
        val i = Intent(this, PanoActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (Build.VERSION.SDK_INT >= 34) {
            startActivityAndCollapse(PendingIntent.getActivity(this, 7, i, PendingIntent.FLAG_IMMUTABLE))
        } else {
            @Suppress("DEPRECATION", "StartActivityAndCollapseDeprecated")
            startActivityAndCollapse(i)
        }
    }
}

/** Görünmez, anlık ekran: panoyu okur (odak gerekli), Köprü'ye "paylaşılan metin" olarak verir, kapanır. */
class PanoActivity : Activity() {
    private var done = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        KopruEngine.ensure(applicationContext)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || done) return
        done = true
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val text = cm.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString().orEmpty()
        if (text.isBlank()) {
            Toast.makeText(this, NativeBridge.t(this, "Pano boş", "Clipboard is empty"), Toast.LENGTH_SHORT).show()
        } else {
            NativeBridge.deliverShare(mapOf("text" to text, "open" to false, "tile" to true))
            Toast.makeText(this, NativeBridge.t(this, "Bilgisayara gönderiliyor", "Sending to PC"), Toast.LENGTH_SHORT).show()
        }
        finish()
        overridePendingTransition(0, 0)
    }
}
