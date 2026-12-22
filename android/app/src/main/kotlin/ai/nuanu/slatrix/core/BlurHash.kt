package ai.nuanu.slatrix.core

import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.withSign

/**
 * A picture's blurred colors, which its event carries, shown while it loads: [SIDE] × [SIDE] opaque ARGB [pixels] to
 * stretch over its box.
 */
class BlurHash private constructor(private val hash: String, val pixels: IntArray) {
    override fun equals(other: Any?) = other is BlurHash && other.hash == hash
    override fun hashCode() = hash.hashCode()

    companion object {
        const val SIDE = 32
        private const val DIGITS = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#$%*+,-.:;=?@[]^_{|}~"

        /** Null for anything but a whole hash, since the sender wrote it: at most 9 × 9 colors, and exactly as long as they take. */
        fun decode(hash: String?): BlurHash? {
            if (hash == null || hash.length !in 6..4 + 2 * 9 * 9 || hash.any { it !in DIGITS }) return null
            fun number(from: Int, to: Int) = (from until to).fold(0) { value, index -> value * 83 + DIGITS.indexOf(hash[index]) }
            val columns = number(0, 1) % 9 + 1
            val rows = number(0, 1) / 9 + 1
            if (rows > 9 || hash.length != 4 + 2 * columns * rows) return null
            val average = number(2, 6)
            val waves = (1 until columns * rows).map { number(4 + 2 * it, 6 + 2 * it) }
            if (average > 0xFFFFFF || waves.any { it >= 19 * 19 * 19 }) return null
            val strongest = (number(1, 2) + 1) / 166f
            // Each color as linear red, green and blue: the average, then how far each wave strays from it.
            val colors = Array(columns * rows) { index ->
                if (index == 0) FloatArray(3) { linear(average shr 16 - 8 * it and 0xFF) }
                else waves[index - 1].let { value ->
                    intArrayOf(value / 361, value / 19 % 19, value % 19)
                        .map { ((it - 9) / 9f).let { part -> (part * part).withSign(part) } * strongest }.toFloatArray()
                }
            }
            val cosines = Array(9) { wave -> FloatArray(SIDE) { cos(PI * wave * it / SIDE).toFloat() } }
            return BlurHash(hash, IntArray(SIDE * SIDE) { pixel ->
                var argb = 0xFF
                for (channel in 0..2) {
                    var sum = 0f
                    for (row in 0 until rows) for (column in 0 until columns) {
                        sum += colors[row * columns + column][channel] * cosines[column][pixel % SIDE] * cosines[row][pixel / SIDE]
                    }
                    argb = argb shl 8 or encoded(sum)
                }
                argb
            })
        }

        private fun linear(value: Int) = (value / 255f).let { if (it <= 0.04045f) it / 12.92f else ((it + 0.055f) / 1.055f).pow(2.4f) }

        private fun encoded(value: Float) = value.coerceIn(0f, 1f)
            .let { if (it <= 0.0031308f) it * 12.92f else 1.055f * it.pow(1 / 2.4f) - 0.055f }.times(255).roundToInt()
    }
}
