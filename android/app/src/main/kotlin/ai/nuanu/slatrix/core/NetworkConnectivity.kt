package ai.nuanu.slatrix.core

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow

data class NetworkStatus(val available: Boolean, val routeChanged: Boolean = false)

private fun routeSignature(capabilities: NetworkCapabilities): Int {
    var mask = 0
    if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) mask = mask or 1
    if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) mask = mask or 2
    if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) mask = mask or 4
    if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) mask = mask or 8
    return mask
}

internal fun networkAvailability(context: Context): Flow<NetworkStatus> = callbackFlow {
    val connectivity = context.getSystemService(ConnectivityManager::class.java)
    val lock = Any()
    var current: Network? = null
    var currentTransports: Int? = null
    var currentValidated: Boolean? = null
    var everValidated = false
    var heardCallback = false
    val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = synchronized(lock) {
            heardCallback = true
            val changed = current != null && current != network
            val caps = connectivity.getNetworkCapabilities(network)
            current = network
            currentTransports = caps?.let(::routeSignature)
            currentValidated = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            everValidated = currentValidated == true
            trySend(NetworkStatus(true, routeChanged = changed))
            Unit
        }
        override fun onLost(network: Network) = synchronized(lock) {
            heardCallback = true
            if (current == network) {
                current = null
                currentTransports = null
                currentValidated = null
                everValidated = false
                trySend(NetworkStatus(false))
            }
        }
        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
            synchronized(lock) {
                if (current != network) return
                val transports = routeSignature(capabilities)
                val validated = capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                // A VPN keeps the same Network object while its underlying transport switches (e.g. Wi-Fi to LTE) or
                // its tunnel loses and regains validation; treat both as route changes so dead sockets restart at once.
                val transportChanged = currentTransports != null && currentTransports != transports
                val becameValidated = validated && currentValidated != true
                val regainedAfterLoss = becameValidated && everValidated
                currentTransports = transports
                currentValidated = validated
                if (validated) everValidated = true
                when {
                    transportChanged || regainedAfterLoss -> trySend(NetworkStatus(true, routeChanged = true))
                    becameValidated -> trySend(NetworkStatus(true))
                }
            }
        }
    }
    connectivity.registerDefaultNetworkCallback(callback)
    // The initial snapshot must not overwrite a newer callback, and a phone with no network gets no onAvailable.
    synchronized(lock) {
        if (!heardCallback) {
            current = connectivity.activeNetwork
            val caps = current?.let(connectivity::getNetworkCapabilities)
            currentTransports = caps?.let(::routeSignature)
            currentValidated = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            everValidated = currentValidated == true
            trySend(NetworkStatus(current != null))
        }
    }
    awaitClose { connectivity.unregisterNetworkCallback(callback) }
}
