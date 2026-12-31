package com.davhau.phoneadb

import android.net.ssl.SSLSockets
import io.github.muntashirakon.crypto.spake2.Spake2Context
import io.github.muntashirakon.crypto.spake2.Spake2Role
import java.io.Closeable
import java.io.DataInputStream
import java.io.IOException
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import javax.net.ssl.SSLException
import javax.net.ssl.SSLSocket

/** adbd does not accept this app's key (any more). */
class NotPaired : IOException("the phone's adb does not know this app's key")

private val LOOPBACK: InetAddress = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))

private fun dial(port: Int, connectMs: Int, readMs: Int) = Socket().apply {
    try {
        connect(InetSocketAddress(LOOPBACK, port), connectMs)
        soTimeout = readMs
        tcpNoDelay = true
    } catch (e: Throwable) {
        close()
        throw e
    }
}

/** What adbd accepts as a client's TLS: any certificate, it only looks at the RSA key in it. */
private fun tls(raw: Socket, port: Int): SSLSocket =
    (AdbKey.tls.socketFactory.createSocket(raw, "127.0.0.1", port, true) as SSLSocket).apply {
        enabledProtocols = arrayOf("TLSv1.3")
        startHandshake()
    }

/**
 * One adb session with this phone's own adbd. Services run one after the other, which is all the recovery needs.
 * Protocol: packages/modules/adb/protocol.txt in AOSP.
 *
 * Only over TLS, as on the port of Wireless debugging. adb's older login, a signed token as on port 5555, is not bound
 * to the connection: another app that listens there could pass adbd's token on to be signed here and get a shell.
 */
class AdbSession private constructor(private var socket: Socket) : Closeable {
    private class Message(val command: Int, val arg0: Int, val arg1: Int, val data: ByteArray)

    private var input = DataInputStream(socket.getInputStream())
    private var output: OutputStream = socket.getOutputStream()
    private var streams = 0
    private var end: ScheduledFuture<*>? = null

    private fun login(port: Int) {
        send(CNXN, VERSION, MAX_DATA, "host::\u0000".toByteArray())
        while (true) {
            val m = try {
                receive()
            } catch (e: SSLException) {
                // In TLS 1.3 a client learns only from the first read that its certificate was refused.
                throw NotPaired()
            }
            when (m.command) {
                CNXN -> if (socket is SSLSocket) return else throw IOException("adb without TLS")
                STLS -> {
                    if (socket is SSLSocket) throw IOException("a second STLS")
                    send(STLS, STLS_VERSION, 0, ByteArray(0))
                    val secure = tls(socket, port)
                    socket = secure
                    input = DataInputStream(secure.inputStream)
                    output = secure.outputStream
                }
                else -> throw IOException("unexpected adb message ${m.command.toString(16)}")
            }
        }
    }

    /** The output of a service, for example `shell:id`. */
    fun run(service: String): String {
        val id = ++streams
        send(OPEN, id, 0, "$service\u0000".toByteArray())
        val out = StringBuilder()
        while (true) {
            val m = receive()
            if (m.arg1 != id) continue
            when (m.command) {
                WRTE -> {
                    if (out.length < MAX_OUTPUT) out.append(m.data.decodeToString())
                    send(OKAY, id, m.arg0, ByteArray(0))
                }
                CLSE -> {
                    if (m.arg0 != 0) send(CLSE, id, m.arg0, ByteArray(0))
                    return out.toString()
                }
            }
        }
    }

    private fun send(command: Int, arg0: Int, arg1: Int, data: ByteArray) {
        output.write(message(command, arg0, arg1, data))
        output.flush()
    }

    private fun receive(): Message {
        val head = ByteArray(24)
        input.readFully(head)
        val b = ByteBuffer.wrap(head).order(ByteOrder.LITTLE_ENDIAN)
        val command = b.int
        val arg0 = b.int
        val arg1 = b.int
        val size = b.int
        b.int
        if (b.int != command.inv() || size !in 0..MAX_DATA) throw IOException("not adb")
        return Message(command, arg0, arg1, ByteArray(size).also { input.readFully(it) })
    }

    override fun close() {
        end?.cancel(false)
        runCatching { socket.close() }
    }

    companion object {
        const val CNXN = 0x4e584e43
        const val STLS = 0x534c5453
        const val AUTH = 0x48545541
        private const val OPEN = 0x4e45504f
        private const val OKAY = 0x59414b4f
        private const val CLSE = 0x45534c43
        private const val WRTE = 0x45545257
        private const val VERSION = 0x01000001
        private const val STLS_VERSION = 0x01000000
        private const val MAX_DATA = 256 * 1024
        private const val MAX_OUTPUT = 1024 * 1024

        /** For a session as a whole: whoever answers must not hold up the recovery by being slow. */
        private const val SESSION_S = 30L
        private val reaper = Executors.newSingleThreadScheduledExecutor()

        fun open(port: Int): AdbSession {
            val raw = dial(port, 3000, 15_000)
            val session = AdbSession(raw)
            session.end = reaper.schedule({ runCatching { raw.close() } }, SESSION_S, TimeUnit.SECONDS)
            try {
                session.login(port)
                return session
            } catch (e: Throwable) {
                session.close()
                throw e
            }
        }

        fun message(command: Int, arg0: Int, arg1: Int, data: ByteArray): ByteArray =
            ByteBuffer.allocate(24 + data.size).order(ByteOrder.LITTLE_ENDIAN)
                .putInt(command).putInt(arg0).putInt(arg1).putInt(data.size).putInt(data.sumOf { it.toInt() and 0xff })
                .putInt(command.inv()).put(data).array()
    }
}

/** Who has the far end of a connection from this app to `port` on 127.0.0.1, from /proc/net/tcp and tcp6, which only adb's shell may read. */
object Owner {
    private const val V4 = "0100007F"
    private const val V6 = "0000000000000000FFFF0000$V4"

    /** Null: not there. 0 also means that nobody has accepted the connection yet. */
    fun uid(tables: String, port: Int, ours: Int): Int? = tables.lineSequence().map { it.trim().split(Regex("\\s+")) }.firstOrNull { f ->
        // Whole addresses: someone else could use the same port number from another address.
        f.size > 7 && listOf(V4, V6).any { f[1] == "$it:%04X".format(port) && f[2] == "$it:%04X".format(ours) }
    }?.get(7)?.toIntOrNull()
}

/** Pairing with a code, as `adb pair` does it: pairing_connection/ and pairing_auth/ in AOSP's adb. */
object Pairing {
    enum class Result { PAIRED, WRONG_CODE, NOT_HERE }

    private const val MESSAGE: Byte = 0
    private const val PEER_INFO: Byte = 1
    private const val PEER_INFO_SIZE = 8192

    /** The code is not sent: whoever listens on a wrong port gets one guess at it. */
    fun pair(port: Int, code: String): Result {
        val raw = try {
            dial(port, 1000, 3000)
        } catch (e: IOException) {
            return Result.NOT_HERE
        }
        raw.use {
            val auth: PairingAuth
            val input: DataInputStream
            val output: OutputStream
            try {
                val socket = tls(raw, port)
                val exported = SSLSockets.exportKeyingMaterial(socket, "adb-label\u0000", null, 64) ?: return Result.NOT_HERE
                auth = PairingAuth(Spake2Role.Alice, code.toByteArray() + exported)
                input = DataInputStream(socket.inputStream)
                output = socket.outputStream
                write(output, MESSAGE, auth.message)
                auth.finish(read(input, MESSAGE))
            } catch (e: IOException) {
                return Result.NOT_HERE
            }
            // From here on it is adbd's pairing window.
            val info = AdbKey.adbPublicKey()
            return try {
                write(output, PEER_INFO, auth.encrypt(ByteArray(PEER_INFO_SIZE).also { info.copyInto(it, 1) }))
                auth.decrypt(read(input, PEER_INFO))
                Result.PAIRED
            } catch (e: AEADBadTagException) {
                Result.WRONG_CODE
            } catch (e: IOException) {
                // adbd could not read ours and hung up first.
                Result.WRONG_CODE
            }
        }
    }

    private fun write(out: OutputStream, type: Byte, data: ByteArray) {
        out.write(ByteBuffer.allocate(6 + data.size).put(1).put(type).putInt(data.size).put(data).array())
        out.flush()
    }

    private fun read(input: DataInputStream, type: Byte): ByteArray {
        val version = input.readByte()
        val kind = input.readByte()
        val size = input.readInt()
        if (version != 1.toByte() || kind != type || size !in 1..2 * PEER_INFO_SIZE) throw IOException("not adb's pairing")
        return ByteArray(size).also { input.readFully(it) }
    }
}

/** SPAKE2 over the code and the TLS session, then AES-128-GCM with a counter per direction. */
class PairingAuth(role: Spake2Role, password: ByteArray) {
    private val spake = if (role == Spake2Role.Alice) Spake2Context(role, CLIENT, SERVER) else Spake2Context(role, SERVER, CLIENT)
    val message: ByteArray = spake.generateMessage(password)
    private lateinit var key: SecretKeySpec
    private var sent = 0L
    private var received = 0L

    fun finish(theirs: ByteArray) {
        val secret = try {
            spake.processMessage(theirs)
        } catch (e: IllegalArgumentException) {
            null
        } catch (e: IllegalStateException) {
            null
        } ?: throw IOException("bad pairing message")
        key = SecretKeySpec(hkdf(secret, "adb pairing_auth aes-128-gcm key".toByteArray(), 16), "AES")
    }

    fun encrypt(data: ByteArray): ByteArray = cipher(Cipher.ENCRYPT_MODE, sent++).doFinal(data)
    fun decrypt(data: ByteArray): ByteArray = cipher(Cipher.DECRYPT_MODE, received++).doFinal(data)

    private fun cipher(mode: Int, counter: Long): Cipher {
        val nonce = ByteBuffer.allocate(12).order(ByteOrder.LITTLE_ENDIAN).putLong(counter).array()
        return Cipher.getInstance("AES/GCM/NoPadding").apply { init(mode, key, GCMParameterSpec(128, nonce)) }
    }

    companion object {
        private val CLIENT = "adb pair client\u0000".toByteArray()
        private val SERVER = "adb pair server\u0000".toByteArray()

        /** RFC 5869 with SHA-256 and no salt, for at most 32 bytes. */
        fun hkdf(secret: ByteArray, info: ByteArray, size: Int): ByteArray {
            require(size <= 32)
            fun hmac(key: ByteArray, data: ByteArray) =
                Mac.getInstance("HmacSHA256").run { init(SecretKeySpec(key, "HmacSHA256")); doFinal(data) }
            return hmac(hmac(ByteArray(32), secret), info + 1).copyOf(size)
        }
    }
}
