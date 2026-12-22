package ai.nuanu.slatrix.core

import android.app.Application
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [35])
class RecentSearchesTest {
    private val context = ApplicationProvider.getApplicationContext<Application>()

    // capability: search.recent
    @Test fun recentSearchesSurviveReopeningAndBelongToTheirAccount() {
        RecentSearchStore(context, "@alex:example.org").add("launch plan")
        RecentSearchStore(context, "@alex:example.org").add("budget")
        assertEquals(listOf("budget", "launch plan"), RecentSearchStore(context, "@alex:example.org").recents)
        assertEquals(emptyList<String>(), RecentSearchStore(context, "@sam:example.org").recents)
    }

    // capability: auth.sign-out
    @Test fun signingOutForgetsSearchesAndThreadsAndKeepsLater() {
        val me = "@alex:example.org"
        RecentSearchStore(context, me).add("budget")
        for (name in listOf(WrittenThreads.WRITTEN, CarriedDrafts.THREADS)) WrittenThreads.stored(context, name, me).add("!team:example.org", "\$root")
        val later = SavedList.normalized(listOf(SavedMessage("!team:example.org", "\$plan", 1)), emptyList())
        SavedMessageStore(context, me).save(later)
        forgetWords(context)
        assertEquals(emptyList<String>(), RecentSearchStore(context, me).recents)
        for (name in listOf(WrittenThreads.WRITTEN, CarriedDrafts.THREADS)) {
            assertEquals(emptyList<String>(), WrittenThreads.stored(context, name, me).of("!team:example.org"))
        }
        assertEquals(later, SavedMessageStore(context, me).list)
    }

    @Test fun aSearchTooLongToKeepLeavesTheOthers() {
        RecentSearchStore(context, "@alex:example.org").add("budget")
        RecentSearchStore(context, "@alex:example.org").add("x".repeat(1_025))
        assertEquals(listOf("budget"), RecentSearchStore(context, "@alex:example.org").recents)
    }

    @Test fun storedSearchesThatBreakTheRulesAreDropped() {
        val values = context.getSharedPreferences("recent-searches", 0)
        values.edit().putString("@alex:example.org", """["budget", "${"x".repeat(1_025)}"]""").commit()
        assertEquals(emptyList<String>(), RecentSearchStore(context, "@alex:example.org").recents)
        values.edit().putString("@alex:example.org", "not a list").commit()
        assertEquals(emptyList<String>(), RecentSearchStore(context, "@alex:example.org").recents)
    }
}
