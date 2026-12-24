package ai.nuanu.slatrix.core

/** Russian words of one or two letters in a row, except particles, which belong to the word before them, and the next word. */
private val ShortWords = Regex("""(?<=^|[\s(«])((?:(?!(?:же|ли|бы)\s)[\u0400-\u04FF]{1,2} )+)(\S+)""")
private val BeforeDash = Regex("""(\S+) (?=[–—](?:\s|$))""")

/**
 * This text with the spaces that must not end a line made unbreakable: a preposition stays with its word, and a dash
 * with the one before it. Together they are at most [longest] letters, or a bubble with no room for them would tear a word.
 */
fun String.withTiedWords(longest: Int): String {
    val tied = replace(ShortWords) { if (it.value.length <= longest) it.value.replace(' ', '\u00A0') else it.value }
    return tied.replace(BeforeDash) { if (it.value.length < longest) it.groupValues[1] + '\u00A0' else it.value }
}
