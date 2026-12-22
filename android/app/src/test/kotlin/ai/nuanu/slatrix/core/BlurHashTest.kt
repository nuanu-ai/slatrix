package ai.nuanu.slatrix.core

import kotlin.math.abs
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class BlurHashTest {
    private fun assertColor(hash: String, x: Int, y: Int, expected: Int) {
        val pixels = checkNotNull(BlurHash.decode(hash)) { "$hash didn't decode" }.pixels
        val actual = pixels[y * BlurHash.SIDE + x]
        assertEquals("Opaque", 0xFF, actual ushr 24)
        assertTrue("$hash at $x,$y is ${Integer.toHexString(actual)}, not ${Integer.toHexString(expected)}",
            listOf(16, 8, 0).all { abs((actual shr it and 0xFF) - (expected shr it and 0xFF)) <= 1 })
    }

    // The expected colors were worked out apart from this code, from the published algorithm.
    // capability: message.image
    @Test fun `a hash gives its picture's colors where they were`() {
        assertColor("LEHV6nWB2yk8pyo0adR*.7kCMdnj", 0, 0, 0x87A4B1)
        assertColor("LEHV6nWB2yk8pyo0adR*.7kCMdnj", 31, 0, 0x89A6B5)
        assertColor("LEHV6nWB2yk8pyo0adR*.7kCMdnj", 0, 31, 0x889093)
        assertColor("LEHV6nWB2yk8pyo0adR*.7kCMdnj", 16, 16, 0x9E7D6C)
        assertColor("00TI:j", 9, 9, 0xFF0000)
    }

    // The sender writes the hash, so anything that isn't exactly one leaves the plain placeholder.
    // capability: message.image
    @Test fun `anything but a whole hash is no picture`() {
        val hashes = listOf(null, "", "00TSU", "LEHV6nWB2yk8pyo0adR*.7kCMdn", "LEHV6nWB2yk8pyo0adR*.7kCMdnjj", "LEHV6nWB2yk8pyo0adR*.7kCMd\"j",
            "00~~~~", "100000~~", "~" + "0".repeat(43), "L".repeat(100_000))
        for (hash in hashes) assertNull(hash?.take(40), BlurHash.decode(hash))
    }
}
