package ai.nuanu.slatrix

import ai.nuanu.slatrix.ui.designsystem.DesignTokens
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color as AndroidColor
import android.view.View
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.test.junit4.ComposeContentTestRule
import androidx.compose.ui.test.onNodeWithText
import kotlin.math.abs

/** Which avatar color the tile behind [initials] is a tint of, read by its hue from the pixels just above the letters. */
fun ComposeContentTestRule.avatarColorBehind(initials: String, view: View): Int {
    val letters = onNodeWithText(initials, useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
    val picture = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888).also { view.draw(Canvas(it)) }
    fun hue(color: Int) = FloatArray(3).also { AndroidColor.colorToHSV(color, it) }[0]
    val shown = hue(picture.getPixel(letters.center.x.toInt(), (letters.top - (letters.bottom - letters.top) / 4).toInt()))
    fun distance(color: Color) = abs(hue(color.toArgb()) - shown).let { minOf(it, 360 - it) }
    return DesignTokens.avatarColors.indices.minBy { distance(DesignTokens.avatarColors[it]) }
}
