package app.ferry.ferry

import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Android glue for Ferry's networking (see lib/platform/android_network.dart):
 *  - requests ACCESS_LOCAL_NETWORK on Android 17+ (API 37),
 *  - holds a Wi-Fi multicast lock while the app runs, so UDP broadcast and
 *    mDNS packets reach the app,
 *  - tells Dart when the network changes, so discovery restarts at once,
 *  - holds a low-latency Wi-Fi lock while files move, so power saving does
 *    not throttle the radio.
 */
class MainActivity : FlutterActivity() {
    private val channelName = "app.ferry/network"
    private val localNetworkPermission = "android.permission.ACCESS_LOCAL_NETWORK"
    private val requestCode = 4711

    private var channel: MethodChannel? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var pendingResult: MethodChannel.Result? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val ch = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
        channel = ch
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                "requestLocalNetwork" -> requestLocalNetwork(result)
                "acquireMulticastLock" -> {
                    acquireMulticastLock()
                    watchNetwork()
                    result.success(null)
                }
                "setHighPerformance" -> {
                    setHighPerformance(call.arguments as? Boolean ?: false)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun requestLocalNetwork(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 37 ||
            checkSelfPermission(localNetworkPermission) == PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }
        pendingResult = result
        requestPermissions(arrayOf(localNetworkPermission), requestCode)
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(code, permissions, grantResults)
        if (code == requestCode) {
            val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
            pendingResult?.success(granted)
            pendingResult = null
        }
    }

    private fun acquireMulticastLock() {
        if (multicastLock?.isHeld == true) return
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        multicastLock = wifi.createMulticastLock("ferry-discovery").apply {
            setReferenceCounted(false)
            acquire()
        }
    }

    private fun setHighPerformance(on: Boolean) {
        if (!on) {
            wifiLock?.let { if (it.isHeld) it.release() }
            wifiLock = null
            return
        }
        if (wifiLock?.isHeld == true) return
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        wifiLock = wifi.createWifiLock(highPerformanceMode(), "ferry-transfer").apply {
            setReferenceCounted(false)
            acquire()
        }
    }

    // Low-latency mode (Android 10+) turns off Wi-Fi power save while the app
    // is in front with the screen on, which Ferry ensures during transfers.
    // HIGH_PERF is the older equivalent.
    @Suppress("DEPRECATION")
    private fun highPerformanceMode(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) WifiManager.WIFI_MODE_FULL_LOW_LATENCY
        else WifiManager.WIFI_MODE_FULL_HIGH_PERF

    private fun watchNetwork() {
        if (networkCallback != null) return
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) = notifyChanged()
            override fun onLost(network: Network) = notifyChanged()
            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) = Unit
        }
        cm.registerDefaultNetworkCallback(cb)
        networkCallback = cb
    }

    private fun notifyChanged() {
        runOnUiThread { channel?.invokeMethod("networkChanged", null) }
    }

    override fun onDestroy() {
        networkCallback?.let {
            (getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager).unregisterNetworkCallback(it)
        }
        networkCallback = null
        multicastLock?.let { if (it.isHeld) it.release() }
        wifiLock?.let { if (it.isHeld) it.release() }
        super.onDestroy()
    }
}
