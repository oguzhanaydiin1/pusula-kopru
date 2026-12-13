package dev.oalabs.pusula_kopru

import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * AES-256-GCM: verinin ikinci şifreleme katmanı (lib/core/aes.dart).
 * Android'in kendi şifreleme motoru (javax.crypto) kullanılır: işlemcinin AES donanımıyla çalışır.
 * Arayüzü bekletmemek için çağrılar arka plan iş kuyruğunda işlenir.
 *
 * "seal": şifreli metin | etiket (16) döner.  "open": etiket tutmazsa "tag" hatası döner.
 */
object AesBridge {
    fun attach(messenger: BinaryMessenger) {
        val queue = messenger.makeBackgroundTaskQueue()
        MethodChannel(messenger, "kopru/aes", StandardMethodCodec.INSTANCE, queue).setMethodCallHandler { call, result ->
            val seal = call.method == "seal"
            if (!seal && call.method != "open") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            try {
                val key = call.argument<ByteArray>("k") ?: throw IllegalArgumentException("k")
                val nonce = call.argument<ByteArray>("n") ?: throw IllegalArgumentException("n")
                val data = call.argument<ByteArray>("d") ?: throw IllegalArgumentException("d")
                val aad = call.argument<ByteArray>("a") ?: ByteArray(0)
                if (key.size != 32 || nonce.size != 12) throw IllegalArgumentException("boy")
                val c = Cipher.getInstance("AES/GCM/NoPadding")
                c.init(if (seal) Cipher.ENCRYPT_MODE else Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce))
                if (aad.isNotEmpty()) c.updateAAD(aad)
                val out = c.doFinal(data)
                key.fill(0)
                result.success(out)
            } catch (e: AEADBadTagException) {
                result.error("tag", null, null)
            } catch (e: Exception) {
                result.error("aes", e.javaClass.simpleName, null)
            }
        }
    }
}
