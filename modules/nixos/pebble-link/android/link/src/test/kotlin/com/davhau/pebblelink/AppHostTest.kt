package com.davhau.pebblelink

import java.io.File
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class AppHostTest {
    private fun apk(stamp: String?): File = File.createTempFile("app", ".apk").apply {
        deleteOnExit()
        ZipOutputStream(outputStream()).use { z ->
            z.putNextEntry(ZipEntry("classes.dex"))
            if (stamp != null) {
                z.putNextEntry(ZipEntry("assets/pebble-link.json"))
                z.write(stamp.encodeToByteArray())
            }
        }
    }

    @Test
    fun ownAppPasses() {
        val own = apk("""{"host": "watch.example", "port": 443, "certificates": ["x"]}""")
        assertEquals("watch.example", AppHost.read(own))
        AppHost.check(own, "watch.example")
    }

    @Test
    fun anotherPersonsAppIsRefused() {
        val e = assertFailsWith<IllegalArgumentException> { AppHost.check(apk("""{"host": "watch-roman.example"}"""), "watch.example") }
        assertEquals("the APK belongs to watch-roman.example, this app to watch.example", e.message)
        assertFailsWith<IllegalArgumentException> { AppHost.check(apk("""{"host": "watch.example"}"""), null) }
    }

    @Test
    fun anAppWithoutHostIsRefused() {
        for (stamp in listOf(null, "", "[]", "{}", """{"host": 1}""", """{"host": null}""", "no json")) {
            assertFailsWith<IllegalArgumentException>("$stamp") { AppHost.check(apk(stamp), "watch.example") }
        }
    }
}
