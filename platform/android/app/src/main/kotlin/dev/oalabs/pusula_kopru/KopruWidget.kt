package dev.oalabs.pusula_kopru

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.widget.RemoteViews

/**
 * Ana ekran widget'ı. Durumu (kime bağlı, çevrimiçi mi) Dart tarafı "widgetState" ile yazar;
 * widget yalnız bunu gösterir. "Panoyu gönder" görünmez PanoActivity'yi, "Dosya gönder" uygulamayı
 * dosya seçici açık olarak başlatır.
 */
class KopruWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, mgr: AppWidgetManager, ids: IntArray) {
        for (id in ids) mgr.updateAppWidget(id, views(context))
    }

    companion object {
        private const val KEY_TITLE = "w_title"
        private const val KEY_SUB = "w_sub"
        private const val KEY_ON = "w_on"

        /** Dart'tan: durumu sakla, bütün widget'ları yenile. */
        fun setState(c: Context, title: String, sub: String, on: Boolean) {
            c.getSharedPreferences(NativeBridge.PREFS, Context.MODE_PRIVATE).edit()
                .putString(KEY_TITLE, title).putString(KEY_SUB, sub).putBoolean(KEY_ON, on).apply()
            refresh(c)
        }

        fun refresh(c: Context) {
            val mgr = AppWidgetManager.getInstance(c)
            val ids = mgr.getAppWidgetIds(ComponentName(c, KopruWidget::class.java))
            if (ids.isEmpty()) return
            val v = views(c)
            for (id in ids) mgr.updateAppWidget(id, v)
        }

        private fun views(c: Context): RemoteViews {
            val p = c.getSharedPreferences(NativeBridge.PREFS, Context.MODE_PRIVATE)
            val v = RemoteViews(c.packageName, R.layout.kopru_widget)
            val title = p.getString(KEY_TITLE, null)
            v.setTextViewText(R.id.w_title, title ?: "Pusula Köprü")
            v.setTextViewText(R.id.w_sub, p.getString(KEY_SUB, null) ?: NativeBridge.t(c, "Açmak için dokun", "Tap to open"))
            v.setImageViewResource(R.id.w_dot, if (p.getBoolean(KEY_ON, false)) R.drawable.kopru_dot_on else R.drawable.kopru_dot_off)
            v.setTextViewText(R.id.w_clip, NativeBridge.t(c, "Panoyu gönder", "Send clipboard"))
            v.setTextViewText(R.id.w_file, NativeBridge.t(c, "Dosya gönder", "Send file"))

            val flags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            val open = Intent(c, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            v.setOnClickPendingIntent(R.id.w_root, PendingIntent.getActivity(c, 20, open, flags))
            val clip = Intent(c, PanoActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            v.setOnClickPendingIntent(R.id.w_clip, PendingIntent.getActivity(c, 21, clip, flags))
            val file = Intent(c, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra("kopru_action", "pickFile")
            v.setOnClickPendingIntent(R.id.w_file, PendingIntent.getActivity(c, 22, file, flags))
            return v
        }
    }
}
