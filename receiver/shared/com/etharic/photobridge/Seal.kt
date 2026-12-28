package com.etharic.photobridge

import java.io.DataInputStream
import java.io.EOFException
import java.io.InputStream
import java.security.GeneralSecurityException
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

class BadRequest(val status: Int, message: String) : Exception(message)

/**
 * AES-256-GCM with the key from the pairing code. Only the two phones have it, so it both hides the content from the
 * relay and proves who is asking. A sealed piece is nonce (12) + content + tag (16); bodies are sealed in 1 MiB segments.
 */
class Seal(key: ByteArray) {
    private val key = SecretKeySpec(key, "AES")
    fun open(sealed: ByteArray, length: Int = sealed.size): ByteArray {
        if (length < 28) throw GeneralSecurityException("too short")
        return Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, sealed, 0, 12)) }.doFinal(sealed, 12, length - 12)
    }
    fun close(plain: ByteArray): ByteArray = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, key) }.let { it.iv + it.doFinal(plain) }

    /** Opens a body segment by segment. A body that stops early is an error, never a short file. */
    fun stream(source: InputStream, plainLength: Long) = object : InputStream() {
        private val input = DataInputStream(source); private val sealed = ByteArray(SEGMENT + 28)
        private var plain = ByteArray(0); private var at = 0; private var left = plainLength
        override fun read(): Int = ByteArray(1).let { if (read(it, 0, 1) < 0) -1 else it[0].toInt() and 0xff }
        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (at == plain.size) {
                if (left <= 0) return -1
                val size = minOf(left, SEGMENT.toLong()).toInt()
                input.readFully(sealed, 0, size + 28)
                plain = try { open(sealed, size + 28) } catch (e: GeneralSecurityException) { throw BadRequest(422, "a part was damaged on the way") }
                at = 0; left -= size
            }
            val n = minOf(len, plain.size - at)
            System.arraycopy(plain, at, b, off, n); at += n
            return n
        }
    }
    companion object { const val SEGMENT = 1 shl 20 }
}
