package dev.oalabs.pusula_kopru

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.net.Inet4Address
import java.net.NetworkInterface

/**
 * Ağsız doğrudan aktarım: telefon, yalnız bu oturum için rastgele adlı ve parolalı yerel bir erişim
 * noktası açar (internet paylaşmaz). Ad ve parola bilgisayara zaten şifreli olan bağlantıdan gider.
 */
object DirectAp {
    private var res: WifiManager.LocalOnlyHotspotReservation? = null

    fun hasPermission(c: Context): Boolean =
        if (Build.VERSION.SDK_INT >= 33) c.checkSelfPermission(Manifest.permission.NEARBY_WIFI_DEVICES) == PackageManager.PERMISSION_GRANTED
        else c.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED

    fun requestPermission(a: Activity?) {
        a ?: return
        if (Build.VERSION.SDK_INT >= 33) a.requestPermissions(arrayOf(Manifest.permission.NEARBY_WIFI_DEVICES), 4712)
        else a.requestPermissions(arrayOf(Manifest.permission.ACCESS_FINE_LOCATION), 4712)
    }

    /** cb: {ssid, pass, ip} ya da {err} */
    fun start(c: Context, cb: (Map<String, Any?>) -> Unit) {
        if (Build.VERSION.SDK_INT < 26) { cb(mapOf("err" to "surum")); return }
        if (!hasPermission(c)) { cb(mapOf("err" to "izin")); return }
        stop()
        val wm = c.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        val main = Handler(Looper.getMainLooper())
        var done = false
        fun once(m: Map<String, Any?>) { if (!done) { done = true; cb(m) } }
        try {
            wm.startLocalOnlyHotspot(object : WifiManager.LocalOnlyHotspotCallback() {
                override fun onStarted(r: WifiManager.LocalOnlyHotspotReservation) {
                    res = r
                    var ssid: String? = null
                    var pass: String? = null
                    if (Build.VERSION.SDK_INT >= 30) {
                        val sc = r.softApConfiguration
                        ssid = if (Build.VERSION.SDK_INT >= 33) sc.wifiSsid?.toString()?.trim('"') else @Suppress("DEPRECATION") sc.ssid
                        pass = sc.passphrase
                    } else {
                        @Suppress("DEPRECATION") val wc = r.wifiConfiguration
                        @Suppress("DEPRECATION") ssid = wc?.SSID
                        @Suppress("DEPRECATION") pass = wc?.preSharedKey
                    }
                    // Erişim noktasının adresi birkaç yüz ms içinde gelir
                    main.postDelayed({ once(mapOf("ssid" to ssid, "pass" to pass, "ip" to apAddress())) }, 900)
                }
                override fun onStopped() { res = null }
                override fun onFailed(reason: Int) { once(mapOf("err" to if (reason == ERROR_INCOMPATIBLE_MODE) "paylasim" else "acilmadi")) }
            }, main)
        } catch (e: SecurityException) {
            once(mapOf("err" to "izin"))
        } catch (e: Exception) {
            once(mapOf("err" to "acilmadi"))
        }
    }

    fun stop() {
        try { res?.close() } catch (_: Exception) {}
        res = null
    }

    val active get() = res != null

    /** Erişim noktası arayüzünün IPv4 adresi (ap0, swlan0, wlan1…; genelde 192.168.x.1) */
    private fun apAddress(): String? = try {
        NetworkInterface.getNetworkInterfaces().toList()
            .filter { it.isUp && (it.name.startsWith("ap") || it.name.startsWith("swlan") || it.name.startsWith("wlan") || it.name.startsWith("softap")) }
            .flatMap { it.inetAddresses.toList() }
            .filterIsInstance<Inet4Address>()
            .map { it.hostAddress }
            .firstOrNull { it != null && it.endsWith(".1") }
    } catch (_: Exception) { null }
}
