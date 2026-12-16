package dev.oalabs.pusula_kopru

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.ContactsContract
import android.provider.Telephony
import android.telephony.SmsManager

/**
 * SMS: bilgisayardan okuma ve gönderme. İzinler yalnız KOPRU_SMS=1 ile derlenen APK'da vardır
 * (Google Play Protect, Play dışından kurulan ve SMS izni isteyen uygulamaları engelleyebiliyor).
 */
object SmsAccess {
    private val perms = arrayOf(Manifest.permission.READ_SMS, Manifest.permission.SEND_SMS, Manifest.permission.READ_CONTACTS)

    /** Bu APK'da SMS izinleri bildirilmiş mi */
    fun available(c: Context): Boolean = try {
        @Suppress("DEPRECATION")
        val info = c.packageManager.getPackageInfo(c.packageName, PackageManager.GET_PERMISSIONS)
        info.requestedPermissions?.contains(Manifest.permission.READ_SMS) == true
    } catch (_: Exception) {
        false
    }

    fun hasPermission(c: Context): Boolean =
        perms.take(2).all { c.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }

    fun request(a: Activity?) {
        if (a == null || Build.VERSION.SDK_INT < 23) return
        a.requestPermissions(perms, 52)
    }

    private val names = HashMap<String, String?>()

    private fun contact(c: Context, address: String): String? {
        if (names.containsKey(address)) return names[address]
        var name: String? = null
        if (c.checkSelfPermission(Manifest.permission.READ_CONTACTS) == PackageManager.PERMISSION_GRANTED) {
            try {
                val uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(address))
                c.contentResolver.query(uri, arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME), null, null, null)?.use {
                    if (it.moveToFirst()) name = it.getString(0)
                }
            } catch (_: Exception) {}
        }
        names[address] = name
        return name
    }

    /** Konuşmalar: her birinin son iletisi, en yeniden eskiye */
    fun threads(c: Context, limit: Int): List<Map<String, Any?>> {
        val out = ArrayList<Map<String, Any?>>()
        val seen = HashSet<Long>()
        c.contentResolver.query(
            Telephony.Sms.CONTENT_URI,
            arrayOf(Telephony.Sms.THREAD_ID, Telephony.Sms.ADDRESS, Telephony.Sms.BODY, Telephony.Sms.DATE, Telephony.Sms.TYPE, Telephony.Sms.READ),
            null, null, "${Telephony.Sms.DATE} DESC"
        )?.use { cur ->
            while (cur.moveToNext() && out.size < limit) {
                val tid = cur.getLong(0)
                if (!seen.add(tid)) continue
                val addr = cur.getString(1) ?: ""
                out.add(
                    mapOf(
                        "thread" to tid, "address" to addr, "name" to contact(c, addr),
                        "body" to (cur.getString(2) ?: "").take(200), "date" to cur.getLong(3),
                        "out" to (cur.getInt(4) == Telephony.Sms.MESSAGE_TYPE_SENT), "read" to (cur.getInt(5) == 1)
                    )
                )
            }
        }
        return out
    }

    /** Bir konuşmanın iletileri, eskiden yeniye */
    fun messages(c: Context, thread: Long, limit: Int): List<Map<String, Any?>> {
        val out = ArrayList<Map<String, Any?>>()
        c.contentResolver.query(
            Telephony.Sms.CONTENT_URI,
            arrayOf(Telephony.Sms.BODY, Telephony.Sms.DATE, Telephony.Sms.TYPE, Telephony.Sms.ADDRESS),
            "${Telephony.Sms.THREAD_ID} = ?", arrayOf(thread.toString()), "${Telephony.Sms.DATE} DESC LIMIT $limit"
        )?.use { cur ->
            while (cur.moveToNext()) {
                out.add(
                    mapOf(
                        "body" to (cur.getString(0) ?: ""), "date" to cur.getLong(1),
                        "out" to (cur.getInt(2) == Telephony.Sms.MESSAGE_TYPE_SENT || cur.getInt(2) == Telephony.Sms.MESSAGE_TYPE_OUTBOX),
                        "address" to (cur.getString(3) ?: "")
                    )
                )
            }
        }
        out.reverse()
        return out
    }

    fun send(c: Context, address: String, body: String): Boolean = try {
        @Suppress("DEPRECATION")
        val sm = if (Build.VERSION.SDK_INT >= 31) c.getSystemService(SmsManager::class.java) else SmsManager.getDefault()
        val parts = sm.divideMessage(body)
        if (parts.size > 1) sm.sendMultipartTextMessage(address, null, parts, null, null)
        else sm.sendTextMessage(address, null, body, null, null)
        true
    } catch (_: Exception) {
        false
    }
}
