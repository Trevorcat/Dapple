package com.dapple.dapple

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** AES-GCM values in private preferences, keyed by an Android Keystore key. The key name is bound as AAD. */
class SecretStore(private val context: Context) {
    private val secrets get() = context.getSharedPreferences(PREFS_FILE, Context.MODE_PRIVATE)

    private fun secretKey(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
        }.generateKey()
    }

    fun write(key: String, value: String) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, secretKey()); updateAAD(key.toByteArray(Charsets.UTF_8)) }
        val encrypted = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        check(secrets.edit().putString(key, Base64.encodeToString(cipher.iv + encrypted, Base64.NO_WRAP)).commit())
    }

    fun read(key: String): String? {
        val stored = secrets.getString(key, null) ?: return null
        val bytes = Base64.decode(stored, Base64.NO_WRAP)
        require(bytes.size >= 28)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(128, bytes.copyOfRange(0, 12))); updateAAD(key.toByteArray(Charsets.UTF_8))
        }
        return String(cipher.doFinal(bytes.copyOfRange(12, bytes.size)), Charsets.UTF_8)
    }

    fun delete(key: String) { check(secrets.edit().remove(key).commit()) }

    private companion object {
        // Storage names of the first release, which only held the Sony credentials. They are kept byte for byte so that
        // credentials already stored on a phone keep working; the strings name the storage, not a brand-specific code path.
        const val PREFS_FILE = "sony_encrypted_secrets"
        const val KEY_ALIAS = "dapple.sony.secrets.v1"
    }
}
