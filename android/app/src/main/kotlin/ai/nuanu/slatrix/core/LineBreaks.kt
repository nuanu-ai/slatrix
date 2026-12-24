package ai.nuanu.slatrix.core

/** Russian particles, which belong to the word before them. */
private val Particles = setOf("же", "ли", "бы")

/**
 * This text with the spaces that must not end a line made unbreakable: a word of one or two Cyrillic letters stays with
 * the next one, and a dash with the one before it. Together they are at most [longest] letters, or a bubble with no
 * room for them would tear a word.
 */
fun String.withTiedWords(longest: Int): String {
    val words = split(' ')
    return buildString(length) {
        append(words[0])
        var together = words[0].length
        for (index in 1 until words.size) {
            val word = words[index]
            val length = together + 1 + word.length
            val tied = length <= longest && (words[index - 1].isShortWord() || word.startsWith('—') || word.startsWith('–'))
            append(if (tied) '\u00A0' else ' ').append(word)
            together = if (tied) length else word.length
        }
    }
}

private fun String.isShortWord(): Boolean {
    val word = trimStart('(', '«')
    return word.length in 1..2 && word.all { it in '\u0400'..'\u04FF' } && word !in Particles
}
