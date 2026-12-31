package com.davhau.phoneadb

import io.github.muntashirakon.crypto.spake2.Spake2Role
import java.math.BigInteger
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.KeyPairGenerator
import java.security.interfaces.RSAPublicKey
import java.util.Base64
import javax.crypto.AEADBadTagException
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class AdbTest {
    private fun hex(s: String) = s.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    /** RFC 5869, test case 3: no salt, no info. */
    @Test
    fun hkdf() {
        val got = PairingAuth.hkdf(ByteArray(22) { 0x0b }, ByteArray(0), 32)
        assertContentEquals(hex("8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d"), got)
    }

    @Test
    fun bothSidesOfAPairingAgreeOnlyWithTheSameCode() {
        val phone = PairingAuth(Spake2Role.Bob, "123456".toByteArray())
        val app = PairingAuth(Spake2Role.Alice, "123456".toByteArray())
        app.finish(phone.message)
        phone.finish(app.message)
        for (text in listOf("one", "two")) assertEquals(text, phone.decrypt(app.encrypt(text.toByteArray())).decodeToString())

        val other = PairingAuth(Spake2Role.Alice, "123457".toByteArray())
        val again = PairingAuth(Spake2Role.Bob, "123456".toByteArray())
        other.finish(again.message)
        again.finish(other.message)
        assertFailsWith<AEADBadTagException> { again.decrypt(other.encrypt(ByteArray(8))) }
    }

    @Test
    fun aMessageHasAdbsHeader() {
        val m = AdbSession.message(AdbSession.CNXN, 1, 2, byteArrayOf(-1, 1))
        val b = ByteBuffer.wrap(m).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals("CNXN", m.copyOf(4).decodeToString())
        // command, arg0, arg1, length, sum of the bytes, command inverted
        assertEquals(listOf(AdbSession.CNXN, 1, 2, 2, 256, AdbSession.CNXN.inv()), List(6) { b.int })
        assertEquals(26, m.size)
    }

    /** As the kernel prints them (net/ipv4/tcp_ipv4.c). */
    @Test
    fun theFarEndOfAConnection() {
        fun line(local: String, far: String, uid: Int) = "   1: $local $far 01 00000000:00000000 00:00000000 00000000  $uid        0 4711 1 0000000000000000 20 4 30 10 -1"
        val here = "0100007F"
        val mapped = "0000000000000000FFFF00000100007F"
        val head = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode"
        val ours = line("$here:9C40", "$here:15B3", 10234)
        assertEquals(2000, Owner.uid(listOf(head, ours, head, line("$mapped:15B3", "$mapped:9C40", 2000)).joinToString("\n"), 5555, 40000))
        assertEquals(10300, Owner.uid(listOf(ours, line("$here:15B3", "$here:9C40", 10300)).joinToString("\n"), 5555, 40000))
        // Another app's connection to the real adbd from the same port of another address, beside ours to that app.
        val decoy = line("$mapped:15B3", "0000000000000000FFFF00000500007F:9C40", 2000)
        assertEquals(10300, Owner.uid(listOf(decoy, line("$here:15B3", "$here:9C40", 10300)).joinToString("\n"), 5555, 40000))
        assertEquals(null, Owner.uid(listOf(ours, decoy).joinToString("\n"), 5555, 40000))
    }

    /** android_pubkey.c: what adbd computes with has to belong to the key. */
    @Test
    fun publicKeyInAndroidsForm() {
        val key = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair().public as RSAPublicKey
        val text = AdbKey.encode(key).decodeToString()
        assertEquals("phone-adb@this-phone\u0000", text.substringAfter(' '))
        val b = ByteBuffer.wrap(Base64.getDecoder().decode(text.substringBefore(' '))).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(524, b.remaining())
        val word = BigInteger.ONE.shiftLeft(32)
        fun number() = BigInteger(1, ByteArray(256).also { b.get(it) }.reversedArray())
        assertEquals(64, b.int)
        val inverse = BigInteger.valueOf(b.int.toLong() and 0xffffffffL)
        assertEquals(word - BigInteger.ONE, (inverse * key.modulus).mod(word))
        assertEquals(key.modulus, number())
        assertEquals(BigInteger.ONE.shiftLeft(4096).mod(key.modulus), number())
        assertEquals(65537, b.int)
    }
}
