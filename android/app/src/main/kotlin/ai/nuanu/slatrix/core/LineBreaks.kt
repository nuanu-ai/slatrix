package ai.nuanu.slatrix.core

/** A Russian word of one or two letters and its space, except a particle, which belongs to the word before it. */
private val ShortWord = Regex("""(?<=^|[\s(«])(?!(?:же|ли|бы)\s)([\u0400-\u04FF]{1,2}) (?=\S{1,18}(?:\s|$))""")
private val BeforeDash = Regex(""" (?=[–—](?:\s|$))""")

/**
 * This text with the spaces that must not end a line made unbreakable: a preposition stays with its word, and a dash
 * with the one before it. A word too long to be sure of its room stays free, or a narrow bubble would tear it.
 */
fun String.withTiedWords(): String = replace(ShortWord, "$1\u00A0").replace(BeforeDash, "\u00A0")
