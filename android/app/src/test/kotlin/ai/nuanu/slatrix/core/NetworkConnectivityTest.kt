package ai.nuanu.slatrix.core

import android.app.Application
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowNetwork
import org.robolectric.shadows.ShadowNetworkCapabilities

@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [35])
@OptIn(ExperimentalCoroutinesApi::class)
class NetworkConnectivityTest {
    @Test fun networkChangesArriveAtOnceAndLosingAnOldNetworkDoesNotDisconnectTheNewOne() = runTest {
        val application = ApplicationProvider.getApplicationContext<Application>()
        val connectivity = shadowOf(application.getSystemService(ConnectivityManager::class.java))
        val available = MutableStateFlow<NetworkStatus?>(null)
        val job = backgroundScope.launch { networkAvailability(application).collect { available.value = it } }
        runCurrent()
        val callback = connectivity.networkCallbacks.single()
        try {
            val wifi = ShadowNetwork.newInstance(1)
            val mobile = ShadowNetwork.newInstance(2)
            callback.onAvailable(wifi)
            runCurrent()
            assertEquals(true, available.value?.available)
            callback.onAvailable(mobile)
            runCurrent()
            assertTrue("A new default route must interrupt the old socket", available.value?.routeChanged == true)
            callback.onLost(wifi)
            runCurrent()
            assertEquals(true, available.value?.available)
            callback.onLost(mobile)
            runCurrent()
            assertEquals(false, available.value?.available)
        } finally {
            job.cancelAndJoin()
        }
        assertFalse(callback in connectivity.networkCallbacks)
    }

    @Test fun underlyingTransportChangeAndValidationRecoveryOnSameVpnNetworkSignalRouteChanged() = runTest {
        val application = ApplicationProvider.getApplicationContext<Application>()
        val connectivity = shadowOf(application.getSystemService(ConnectivityManager::class.java))
        val events = mutableListOf<NetworkStatus>()
        val job = backgroundScope.launch { networkAvailability(application).collect { events += it } }
        runCurrent()
        val callback = connectivity.networkCallbacks.single()
        fun caps(validated: Boolean, vararg transports: Int): NetworkCapabilities =
            ShadowNetworkCapabilities.newInstance().also { nc ->
                val shadow = shadowOf(nc)
                transports.forEach(shadow::addTransportType)
                if (validated) shadow.addCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            }
        try {
            val vpn = ShadowNetwork.newInstance(692)
            // Even if synchronous capabilities already reflect LTE while a queued Wi-Fi callback arrives first,
            // onAvailable must not query capabilities synchronously and manufacture a bogus routeChanged.
            connectivity.setNetworkCapabilities(vpn, caps(true, NetworkCapabilities.TRANSPORT_CELLULAR, NetworkCapabilities.TRANSPORT_VPN))
            callback.onAvailable(vpn)
            runCurrent()
            events.clear()
            callback.onCapabilitiesChanged(vpn, caps(true, NetworkCapabilities.TRANSPORT_WIFI, NetworkCapabilities.TRANSPORT_VPN))
            runCurrent()
            assertEquals(listOf(NetworkStatus(true, routeChanged = false)), events)
            events.clear()

            // Duplicate capability updates (e.g. RSSI / bandwidth ticks) must not emit noise.
            callback.onCapabilitiesChanged(vpn, caps(true, NetworkCapabilities.TRANSPORT_WIFI, NetworkCapabilities.TRANSPORT_VPN))
            runCurrent()
            assertTrue("Unchanged capabilities should not spam reconnects", events.isEmpty())

            // Underlying transport switches from Wi-Fi to LTE while the VPN Network object stays the same.
            callback.onCapabilitiesChanged(vpn, caps(true, NetworkCapabilities.TRANSPORT_CELLULAR, NetworkCapabilities.TRANSPORT_VPN))
            runCurrent()
            assertEquals(listOf(NetworkStatus(true, routeChanged = true)), events)
            events.clear()

            // Losing and regaining validation on the same VPN tunnel must also interrupt blackholed sockets.
            callback.onCapabilitiesChanged(vpn, caps(false, NetworkCapabilities.TRANSPORT_CELLULAR, NetworkCapabilities.TRANSPORT_VPN))
            callback.onCapabilitiesChanged(vpn, caps(true, NetworkCapabilities.TRANSPORT_CELLULAR, NetworkCapabilities.TRANSPORT_VPN))
            runCurrent()
            assertEquals(listOf(NetworkStatus(true, routeChanged = true)), events)
        } finally {
            job.cancelAndJoin()
        }
    }
}
