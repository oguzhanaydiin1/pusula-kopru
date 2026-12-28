package dev.oalabs.pusula_kopru

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.widget.Toast
import io.flutter.embedding.android.FlutterActivity

/**
 * Ekran. Flutter motoru KopruEngine'de tutulur: ekran kapansa da motor (ve yerel sunucu) yaşar.
 */
class MainActivity : FlutterActivity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        KopruEngine.ensure(applicationContext)
        super.onCreate(savedInstanceState)
        NativeBridge.setActivity(this)
        handleIntent(intent)
        installShortcuts()
    }

    /** Simgeye uzun basınca: Deprem modu, Belge tara, Kasa (ana ekran değişmez) */
    private fun installShortcuts() {
        if (android.os.Build.VERSION.SDK_INT < 25) return
        try {
            val sm = getSystemService(android.content.pm.ShortcutManager::class.java) ?: return
            fun sc(id: String, tr: String, en: String, icon: Int) = android.content.pm.ShortcutInfo.Builder(this, id)
                .setShortLabel(NativeBridge.t(this, tr, en))
                .setIcon(android.graphics.drawable.Icon.createWithResource(this, icon))
                .setIntent(Intent(this, MainActivity::class.java).setAction(Intent.ACTION_VIEW)
                    .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP).putExtra("kopru_action", id))
                .build()
            sm.dynamicShortcuts = listOf(
                sc("deprem", "Deprem modu", "Earthquake mode", android.R.drawable.ic_dialog_alert),
                sc("tara", "Belge tara", "Scan document", android.R.drawable.ic_menu_camera),
                sc("kasa", "Kasa", "Vault", android.R.drawable.ic_lock_lock),
            )
        } catch (_: Exception) {}
    }

    override fun getCachedEngineId(): String = KopruEngine.ID

    // Sunum kumandası açıkken ses tuşları slayt geçer
    override fun onKeyDown(keyCode: Int, event: android.view.KeyEvent?): Boolean {
        if (NativeBridge.captureVolume && (keyCode == android.view.KeyEvent.KEYCODE_VOLUME_UP || keyCode == android.view.KeyEvent.KEYCODE_VOLUME_DOWN)) {
            NativeBridge.emit("volumeKey", if (keyCode == android.view.KeyEvent.KEYCODE_VOLUME_UP) "up" else "down")
            return true
        }
        return super.onKeyDown(keyCode, event)
    }

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onResume() {
        super.onResume()
        NativeBridge.setActivity(this)
    }

    override fun onDestroy() {
        NativeBridge.setActivity(null)
        super.onDestroy()
    }

    @Deprecated("Belge tarayıcı sonucu")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (DocScan.onResult(this, requestCode, resultCode, data)) return
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIntent(intent)
    }

    private fun handleIntent(intent: Intent?) {
        if (intent == null) return
        // Bildirime dokunulunca
        intent.getStringExtra("kopru_open_uri")?.let {
            NativeBridge.openUri(it, intent.getStringExtra("kopru_mime"))
            intent.removeExtra("kopru_open_uri")
        }
        // Ana ekran widget'ı: "Dosya gönder"
        intent.getStringExtra("kopru_action")?.let {
            NativeBridge.deliverShare(mapOf("action" to it))
            intent.removeExtra("kopru_action")
        }
        intent.getStringExtra("kopru_open_url")?.let {
            NativeBridge.openInPusula(it)
            intent.removeExtra("kopru_open_url")
        }
        // Paylaş menüsü
        val action = intent.action
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return
        val copy = Intent(intent)
        intent.action = Intent.ACTION_MAIN // aynı paylaşım yeniden işlenmesin
        val ctx: Context = applicationContext
        Thread {
            NativeBridge.readShare(ctx, copy)?.let { NativeBridge.deliverShare(it) }
        }.start()
        // Pusula'dan "Bilgisayara gönder": Köprü ekranı açılmadan gönderip geri çekil
        // (uygulama zaten çalışıyorsa; soğuk açılışta ekran açık kalır ki motor hazırlansın)
        if (copy.getBooleanExtra("dev.oalabs.kopru.OPEN", false) && NativeBridge.isDartReady()) {
            Toast.makeText(this, NativeBridge.t(this, "Bilgisayara gönderiliyor", "Sending to PC"), Toast.LENGTH_SHORT).show()
            finish()
        }
    }
}
