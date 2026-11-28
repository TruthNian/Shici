package dev.shici.shici

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.EventChannel
import java.io.File

class MainActivity: FlutterActivity() {
    private var pending: MethodChannel.Result? = null
    private var source: String? = null
    private var pairingLinks: MethodChannel? = null
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        pairingLinks = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.shici.app/pairing")
        pairingLinks?.setMethodCallHandler { call, result ->
            if (call.method == "takePairingLink") {
                val link = intent?.data?.takeIf {
                    it.scheme == "shici-sync" && it.host == "pair"
                }
                if (link != null) intent.data = null
                result.success(link?.toString())
            } else result.notImplemented()
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.shici.app/system").setMethodCallHandler { call, result ->
            if (call.method == "timeZone") result.success(java.util.TimeZone.getDefault().id)
            else result.notImplemented()
        }
        val connectivity = getSystemService(CONNECTIVITY_SERVICE) as ConnectivityManager
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.shici.app/network").setStreamHandler(object: EventChannel.StreamHandler {
            var callback: ConnectivityManager.NetworkCallback? = null
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
                callback = object: ConnectivityManager.NetworkCallback() {
                    private var validatedNetwork: Network? = null
                    override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
                        val validated = capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                        if (validated && validatedNetwork != network) {
                            validatedNetwork = network
                            runOnUiThread { sink.success(true) }
                        } else if (!validated && validatedNetwork == network) {
                            validatedNetwork = null
                        }
                    }
                    override fun onLost(network: Network) {
                        if (validatedNetwork == network) validatedNetwork = null
                    }
                }
                connectivity.registerDefaultNetworkCallback(callback!!)
            }
            override fun onCancel(arguments: Any?) {
                callback?.let { connectivity.unregisterNetworkCallback(it) }; callback = null
            }
        })
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.shici.app/files").setMethodCallHandler { call, result ->
            if (call.method == "importFile") {
                if (pending != null) { result.error("busy", "文件选择正在进行", null) }
                else {
                    pending = result
                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        // Some document providers label ZIPs as generic binary.
                        // Package validation, rather than the picker, decides validity.
                        type = "*/*"
                    }
                    try { startActivityForResult(intent, 9022) }
                    catch (e: Exception) { pending = null; result.error("open", "无法打开文件选择器", null) }
                }
            } else if (call.method == "discardImport") {
                val path = call.argument<String>("path")
                try {
                    if (path == null) throw IllegalArgumentException()
                    val file = File(path).canonicalFile
                    val directory = file.parentFile ?: throw IllegalArgumentException()
                    if (file.name != "complete.zip" ||
                        !directory.name.startsWith("shici-import-") ||
                        directory.parentFile?.canonicalFile != cacheDir.canonicalFile) {
                        throw IllegalArgumentException()
                    }
                    if (directory.exists() && !directory.deleteRecursively()) {
                        throw IllegalStateException()
                    }
                    result.success(null)
                } catch (e: Exception) { result.error("cleanup", "无法清理导入临时文件", null) }
            } else if (call.method == "exportFile") {
                if (pending != null) { result.error("busy", "文件保存正在进行", null) }
                else {
                    source = call.argument<String>("source")
                    if (source == null || !File(source!!).isFile) result.error("missing", "找不到导出文件", null)
                    else {
                        pending = result
                        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = call.argument<String>("mime") ?: "application/zip"
                            putExtra(Intent.EXTRA_TITLE, call.argument<String>("name") ?: "shici-backup.zip")
                        }
                        try { startActivityForResult(intent, 9021) }
                        catch (e: Exception) { pending = null; result.error("save", e.message, null) }
                    }
                }
            } else result.notImplemented()
        }
    }
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        pairingLinks?.invokeMethod("pairingLinkReceived", null)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 9022) {
            val result = pending ?: return
            pending = null
            val uri = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null) { result.success(null); return }
            // Do not load the document into a Java byte[] or send its bytes over
            // the platform channel: a full content ZIP exceeds the Java heap.
            Thread {
                var directory: File? = null
                try {
                    directory = File.createTempFile("shici-import-", "", cacheDir)
                    if (!directory.delete() || !directory.mkdir()) throw IllegalStateException()
                    val target = File(directory, "complete.zip")
                    contentResolver.openInputStream(uri)?.use { input ->
                        target.outputStream().use { output -> input.copyTo(output) }
                    } ?: throw IllegalStateException()
                    runOnUiThread { result.success(target.absolutePath) }
                } catch (e: Exception) {
                    directory?.deleteRecursively()
                    runOnUiThread { result.error("open", "无法读取所选文件，请重新选择", null) }
                }
            }.start()
            return
        }
        if (requestCode != 9021) return
        val result = pending ?: return
        val path = source
        pending = null; source = null
        if (resultCode != Activity.RESULT_OK || data?.data == null || path == null) { result.success(null); return }
        val uri = data.data!!
        Thread {
            try {
                contentResolver.openOutputStream(uri)?.use { out -> File(path).inputStream().use { it.copyTo(out) } }
                    ?: throw IllegalStateException("不能打开保存位置")
                runOnUiThread { result.success(uri.toString()) }
            } catch (e: Exception) { runOnUiThread { result.error("save", e.message, null) } }
        }.start()
    }
}
