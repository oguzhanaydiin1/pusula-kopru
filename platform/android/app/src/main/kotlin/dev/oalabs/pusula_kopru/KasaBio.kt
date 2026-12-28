package dev.oalabs.pusula_kopru

import android.app.Activity
import android.app.KeyguardManager
import android.content.Context
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Kasayı parmak izi / yüz ile açma.
 *
 * Kasa anahtarı, Android Keystore'daki (donanımda saklanan, dışarı çıkmayan) bir AES anahtarıyla sarılır.
 * Keystore anahtarı yalnız biyometrik doğrulamadan hemen sonra kullanılabilir; yeni bir parmak izi
 * eklenirse geçersiz olur (biri kendi parmağını ekleyip açamasın). Parola her zaman geçerli kalır.
 */
object KasaBio {
    private const val ALIAS = "kopru_kasa_bio"
    private const val STORE = "AndroidKeyStore"

    fun available(ctx: Context): Boolean {
        if (Build.VERSION.SDK_INT < 28) return false
        val km = ctx.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        if (!km.isDeviceSecure) return false
        if (Build.VERSION.SDK_INT >= 30) {
            val bm = ctx.getSystemService(BiometricManager::class.java) ?: return false
            return bm.canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_STRONG) == BiometricManager.BIOMETRIC_SUCCESS
        }
        if (Build.VERSION.SDK_INT == 29) {
            val bm = ctx.getSystemService(BiometricManager::class.java) ?: return false
            @Suppress("DEPRECATION")
            return bm.canAuthenticate() == BiometricManager.BIOMETRIC_SUCCESS
        }
        return true
    }

    private fun key(create: Boolean): SecretKey? {
        val ks = KeyStore.getInstance(STORE).apply { load(null) }
        (ks.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        if (!create) return null
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, STORE)
        val b = KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setUserAuthenticationRequired(true)
            .setInvalidatedByBiometricEnrollment(true)
        if (Build.VERSION.SDK_INT >= 30) b.setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
        gen.init(b.build())
        return gen.generateKey()
    }

    fun remove() {
        try {
            KeyStore.getInstance(STORE).apply { load(null) }.deleteEntry(ALIAS)
        } catch (_: Exception) {}
    }

    /**
     * [encrypt]: data = kasa anahtarı → iv(12)+şifreli; değilse data = iv+şifreli → kasa anahtarı.
     * Sonuç: (ok, veri ya da hata kodu: "iptal" | "gecersiz" | "yok")
     */
    fun run(activity: Activity?, encrypt: Boolean, data: ByteArray, title: String, cancel: String, done: (ByteArray?, String?) -> Unit) {
        if (activity == null || Build.VERSION.SDK_INT < 28) return done(null, "yok")
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        try {
            val k = key(encrypt) ?: return done(null, "gecersiz")
            if (encrypt) cipher.init(Cipher.ENCRYPT_MODE, k)
            else cipher.init(Cipher.DECRYPT_MODE, k, GCMParameterSpec(128, data.copyOfRange(0, 12)))
        } catch (_: KeyPermanentlyInvalidatedException) {
            remove()
            return done(null, "gecersiz")
        } catch (_: Exception) {
            return done(null, "gecersiz")
        }
        val prompt = BiometricPrompt.Builder(activity)
            .setTitle(title)
            .setNegativeButton(cancel, activity.mainExecutor) { _, _ -> done(null, "iptal") }
            .build()
        prompt.authenticate(
            BiometricPrompt.CryptoObject(cipher),
            CancellationSignal(),
            activity.mainExecutor,
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) {
                    try {
                        val c = r.cryptoObject.cipher!!
                        val out = if (encrypt) c.iv + c.doFinal(data) else c.doFinal(data, 12, data.size - 12)
                        done(out, null)
                    } catch (_: Exception) {
                        done(null, "gecersiz")
                    }
                }

                override fun onAuthenticationError(code: Int, msg: CharSequence?) {
                    done(null, "iptal")
                }
            },
        )
    }
}
