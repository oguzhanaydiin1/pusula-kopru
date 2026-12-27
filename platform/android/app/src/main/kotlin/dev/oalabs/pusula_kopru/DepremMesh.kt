package dev.oalabs.pusula_kopru

import android.annotation.SuppressLint
import android.bluetooth.BluetoothManager
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.util.Base64
import com.google.android.gms.nearby.Nearby
import com.google.android.gms.nearby.connection.AdvertisingOptions
import com.google.android.gms.nearby.connection.ConnectionInfo
import com.google.android.gms.nearby.connection.ConnectionLifecycleCallback
import com.google.android.gms.nearby.connection.ConnectionResolution
import com.google.android.gms.nearby.connection.ConnectionsClient
import com.google.android.gms.nearby.connection.ConnectionsStatusCodes
import com.google.android.gms.nearby.connection.DiscoveredEndpointInfo
import com.google.android.gms.nearby.connection.DiscoveryOptions
import com.google.android.gms.nearby.connection.EndpointDiscoveryCallback
import com.google.android.gms.nearby.connection.Payload
import com.google.android.gms.nearby.connection.PayloadCallback
import com.google.android.gms.nearby.connection.PayloadTransferUpdate
import com.google.android.gms.nearby.connection.Strategy
import kotlin.math.abs
import kotlin.math.sqrt

/**
 * Deprem modu: internetsiz telefon-telefon ağı (Nearby Connections, P2P_CLUSTER).
 * Bütün Köprü'lü telefonlar aynı anda hem görünür hem arar; bulunca kendiliğinden bağlanır.
 * Bağlantının kendisi doğrulanmaz: paketler zaten imzalı ve (kişiye özelse) uçtan uca şifreli.
 *
 * Dart'a olaylar ("mesh", {e: ...}):
 *   connected {id} · disconnected {id} · data {id, b(base64)}
 *   beacon {id, rssi} (enkaz altındaki bir telefonun işareti) · shake {g} (güçlü sarsıntı)
 */
object DepremMesh {
    private const val SERVICE = "dev.oalabs.pusula_kopru.deprem"

    /** BLE işaretinin hizmet kimliği (enkaz altı modu) */
    private val BEACON_UUID: ParcelUuid = ParcelUuid.fromString("6b6f7072-752d-6465-7072-656d00000001")
    private val main = Handler(Looper.getMainLooper())
    private var client: ConnectionsClient? = null
    private lateinit var app: Context
    private var myName = "K"
    var running = false
        private set
    private val connected = HashSet<String>()
    private val pending = HashSet<String>()

    private fun emit(e: String, m: Map<String, Any?>) = NativeBridge.emit("mesh", m + ("e" to e))

    private fun c(ctx: Context): ConnectionsClient {
        app = ctx.applicationContext
        return client ?: Nearby.getConnectionsClient(app).also { client = it }
    }

    private val payloads = object : PayloadCallback() {
        override fun onPayloadReceived(id: String, p: Payload) {
            if (p.type != Payload.Type.BYTES) return
            val b = p.asBytes() ?: return
            emit("data", mapOf("id" to id, "b" to Base64.encodeToString(b, Base64.NO_WRAP)))
        }

        override fun onPayloadTransferUpdate(id: String, u: PayloadTransferUpdate) {}
    }

    private val lifecycle = object : ConnectionLifecycleCallback() {
        override fun onConnectionInitiated(id: String, info: ConnectionInfo) {
            // Herkesi kabul et: güvenlik paket düzeyinde (imza + şifre)
            client?.acceptConnection(id, payloads)
        }

        override fun onConnectionResult(id: String, r: ConnectionResolution) {
            pending.remove(id)
            if (r.status.statusCode == ConnectionsStatusCodes.STATUS_OK) {
                connected.add(id)
                emit("connected", mapOf("id" to id))
            }
        }

        override fun onDisconnected(id: String) {
            connected.remove(id)
            emit("disconnected", mapOf("id" to id))
        }
    }

    private val discovery = object : EndpointDiscoveryCallback() {
        override fun onEndpointFound(id: String, info: DiscoveredEndpointInfo) {
            if (info.serviceId != SERVICE || id in connected || id in pending) return
            // İki taraf aynı anda istemesin: adı küçük olan ister
            if (info.endpointName < myName || info.endpointName == myName) return
            pending.add(id)
            client?.requestConnection(myName, id, lifecycle)
                ?.addOnFailureListener { pending.remove(id) }
        }

        override fun onEndpointLost(id: String) {
            pending.remove(id)
        }
    }

    /** Ağı başlat. [name]: rastgele kısa ad (kim olduğumuzu söylemez). */
    fun start(ctx: Context, name: String, done: (Boolean) -> Unit) {
        val cl = c(ctx)
        // Eşleştirmeden gönderme ile aynı anda olmaz
        NearbyConn.stopAll(app)
        myName = name.take(16)
        val strategy = Strategy.P2P_CLUSTER
        cl.startAdvertising(myName, SERVICE, lifecycle, AdvertisingOptions.Builder().setStrategy(strategy).build())
            .addOnCompleteListener {
                cl.startDiscovery(SERVICE, discovery, DiscoveryOptions.Builder().setStrategy(strategy).build())
                    .addOnSuccessListener { running = true; done(true) }
                    .addOnFailureListener { e ->
                        running = (e as? com.google.android.gms.common.api.ApiException)?.statusCode == ConnectionsStatusCodes.STATUS_ALREADY_DISCOVERING
                        done(running)
                    }
            }
    }

    fun stop(ctx: Context) {
        val cl = c(ctx)
        cl.stopAdvertising()
        cl.stopDiscovery()
        cl.stopAllEndpoints()
        connected.clear()
        pending.clear()
        running = false
    }

    fun send(ctx: Context, id: String, data: ByteArray): Boolean {
        if (id !in connected || data.size > ConnectionsClient.MAX_BYTES_DATA_SIZE) return false
        c(ctx).sendPayload(id, Payload.fromBytes(data))
        return true
    }

    // ---------------------------------------------------------------- enkaz altı: BLE işaret

    private var advCb: AdvertiseCallback? = null

    @SuppressLint("MissingPermission")
    fun beacon(ctx: Context, on: Boolean, shortId: ByteArray): Boolean {
        val bt = (ctx.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager).adapter ?: return false
        val adv = bt.bluetoothLeAdvertiser ?: return false
        advCb?.let { try { adv.stopAdvertising(it) } catch (_: Exception) {} }
        advCb = null
        if (!on) return true
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_POWER) // ~1 sn'de bir, pil dostu
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH) // enkaz içinden duyulsun
            .setConnectable(false)
            .build()
        val data = AdvertiseData.Builder()
            .addServiceUuid(BEACON_UUID)
            .addServiceData(BEACON_UUID, shortId.copyOf(8))
            .setIncludeDeviceName(false)
            .build()
        val cb = object : AdvertiseCallback() {}
        advCb = cb
        return try {
            adv.startAdvertising(settings, data, cb)
            true
        } catch (_: Exception) {
            false
        }
    }

    private var scanCb: ScanCallback? = null

    /** Kurtarıcı: yakındaki işaretleri ara, her birinin sinyal gücünü (RSSI) bildir */
    @SuppressLint("MissingPermission")
    fun scanBeacons(ctx: Context, on: Boolean): Boolean {
        val bt = (ctx.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager).adapter ?: return false
        val sc = bt.bluetoothLeScanner ?: return false
        scanCb?.let { try { sc.stopScan(it) } catch (_: Exception) {} }
        scanCb = null
        if (!on) return true
        val cb = object : ScanCallback() {
            override fun onScanResult(type: Int, r: ScanResult) {
                val d = r.scanRecord?.getServiceData(BEACON_UUID) ?: return
                emit("beacon", mapOf("id" to Base64.encodeToString(d, Base64.NO_WRAP or Base64.URL_SAFE), "rssi" to r.rssi))
            }
        }
        scanCb = cb
        return try {
            sc.startScan(
                listOf(ScanFilter.Builder().setServiceUuid(BEACON_UUID).build()),
                ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(),
                cb,
            )
            true
        } catch (_: Exception) {
            false
        }
    }

    // ---------------------------------------------------------------- sarsıntı algılama
    //
    // Kaba bir ölçüt: telefon en az 10 sn hareketsizken (masada, komodinde) birden 3 sn boyunca
    // sürekli 0,25 g'nin üstünde sarsılırsa. Yürümek, cepte taşımak tetiklemez (önce hareketsizlik şartı).

    private var sensorOn = false
    private var calmSince = 0L
    private var shakeStart = 0L
    private var shakeCount = 0
    private var lastFire = 0L
    private var gx = 0f
    private var gy = 0f
    private var gz = 9.81f

    private val sensor = object : SensorEventListener {
        override fun onSensorChanged(e: SensorEvent) {
            // Yer çekimini ayır (basit alçak geçiren süzgeç)
            val a = 0.9f
            gx = a * gx + (1 - a) * e.values[0]
            gy = a * gy + (1 - a) * e.values[1]
            gz = a * gz + (1 - a) * e.values[2]
            val lx = e.values[0] - gx
            val ly = e.values[1] - gy
            val lz = e.values[2] - gz
            val g = sqrt(lx * lx + ly * ly + lz * lz) / 9.81f
            val now = System.currentTimeMillis()
            if (g < 0.05f) {
                if (calmSince == 0L) calmSince = now
                if (shakeStart != 0L && now - shakeStart > 1500) { shakeStart = 0L; shakeCount = 0 }
                return
            }
            if (g > 0.25f) {
                val wasCalm = calmSince != 0L && now - calmSince > 10_000
                if (shakeStart == 0L) {
                    if (!wasCalm) { calmSince = 0L; return }
                    shakeStart = now
                    shakeCount = 0
                }
                shakeCount++
                if (now - shakeStart > 3000 && shakeCount > 25 && now - lastFire > 10 * 60_000) {
                    lastFire = now
                    shakeStart = 0L
                    calmSince = 0L
                    emit("shake", mapOf("g" to g.toDouble()))
                    KopruService.shakeAlert(app)
                }
            } else if (abs(g) > 0.1f && shakeStart == 0L) {
                calmSince = 0L // hafif hareket: hareketsizlik bozuldu
            }
        }

        override fun onAccuracyChanged(s: Sensor?, a: Int) {}
    }

    fun shakeWatch(ctx: Context, on: Boolean) {
        app = ctx.applicationContext
        val sm = app.getSystemService(Context.SENSOR_SERVICE) as SensorManager
        if (!on) {
            if (sensorOn) sm.unregisterListener(sensor)
            sensorOn = false
            return
        }
        if (sensorOn) return
        val acc = sm.getDefaultSensor(Sensor.TYPE_ACCELEROMETER) ?: return
        sensorOn = sm.registerListener(sensor, acc, SensorManager.SENSOR_DELAY_GAME)
    }
}
