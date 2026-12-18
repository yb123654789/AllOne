package com.allone.allone

import android.content.pm.PackageManager
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        MethodChannel(engine.dartExecutor.binaryMessenger, "allone/storage").setMethodCallHandler { call, result ->
            when (call.method) {
                "space" -> result.success(filesDir.usableSpace)
                "compatible" -> {
                    val apk = call.arguments as? String
                    Thread {
                        val ok = runCatching { apk != null && compatible(apk) }.getOrDefault(false)
                        runOnUiThread { result.success(ok) }
                    }.start()
                }
                else -> result.notImplemented()
            }
        }
    }

    // 只允许当前应用的更新。最终签名与轮换证明由系统安装器验证。
    @Suppress("DEPRECATION")
    private fun compatible(path: String): Boolean {
        if (!File(path).isFile) return false
        val modern = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
        val flags = if (modern) PackageManager.GET_SIGNING_CERTIFICATES else PackageManager.GET_SIGNATURES
        val next = packageManager.getPackageArchiveInfo(path, flags) ?: return false
        val here = packageManager.getPackageInfo(packageName, flags)
        if (next.packageName != packageName) return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signer = here.signingInfo?.apkContentsSigners?.singleOrNull() ?: return false
            return next.longVersionCode > here.longVersionCode &&
                next.signingInfo?.signingCertificateHistory?.contains(signer) == true
        }
        val signer = here.signatures?.singleOrNull() ?: return false
        return next.versionCode > here.versionCode && next.signatures?.singleOrNull() == signer
    }
}
