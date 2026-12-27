package com.famledger.app.update

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.security.MessageDigest

/**
 * `com.famledger/update` 的原生端（Dart 那头是 lib/platform/update_channel.dart）。
 * 只管一件事：**核对并安装**下载好的 APK —— SHA-256、包名、签名和现在装的是不是
 * 同一把密钥，三样都过才唤起系统安装器（口径同 car-megaphone 的 Update.verify）；
 * 没放行「安装未知应用」就先把那一页打开。下载在 Dart 那头（好画进度）。
 *
 * `install(path, sha)` 返回 null = 安装器已接手；返回字符串 = 能直接给人看的原因。
 */
class UpdatePlugin(
    private val context: Context,
    messenger: BinaryMessenger,
    private val activityProvider: () -> Activity?,
) : MethodChannel.MethodCallHandler {

    private val channel = MethodChannel(messenger, CHANNEL)

    init {
        channel.setMethodCallHandler(this)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "install" -> install(call, result)
            else -> result.notImplemented()
        }
    }

    private fun install(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        val sha = call.argument<String>("sha").orEmpty()
        if (path.isNullOrEmpty()) {
            result.success("安装包不在了，重新下载一次")
            return
        }
        try {
            val file = File(path)
            if (!file.isFile) {
                result.success("安装包不在了，重新下载一次")
                return
            }
            if (sha.isNotEmpty() && !sha.equals(sha256(file), ignoreCase = true)) {
                file.delete()
                result.success("下载下来的文件不对，再下一次")
                return
            }
            val pm = context.packageManager
            val archive = packageInfoOf(pm, file.path)
            if (archive == null) {
                result.success("安装包是坏的，再下一次")
                return
            }
            if (archive.packageName != context.packageName) {
                result.success("这不是家账的安装包，没有安装")
                return
            }
            val installed = packageInfoOf(pm, context.packageName, installed = true)
            if (!sameSignature(archive, installed)) {
                result.success("安装包的签名和现在用的不一样，没有安装")
                return
            }
            val activity = activityProvider()
            if (activity == null) {
                result.success("界面还没准备好，稍后再试")
                return
            }
            if (!pm.canRequestPackageInstalls()) {
                Log.i(TAG, "先去允许安装未知应用")
                try {
                    activity.startActivity(
                        Intent(
                            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:${context.packageName}"),
                        )
                    )
                } catch (e: Exception) {
                    Log.w(TAG, "没有那一页: $e")
                }
                result.success("先在打开的那一页里允许家账安装应用，回来再点一次「更新」")
                return
            }
            val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
            val intent = Intent(Intent.ACTION_VIEW)
                .setDataAndType(uri, APK_TYPE)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            // 有的系统不认上面那个标志，再点名给安装器一次
            try {
                activity.grantUriPermission(
                    "com.android.packageinstaller", uri, Intent.FLAG_GRANT_READ_URI_PERMISSION
                )
            } catch (_: RuntimeException) {
            }
            activity.startActivity(intent)
            Log.i(TAG, "交给安装器了 ${file.name}")
            result.success(null)
        } catch (e: Exception) {
            Log.w(TAG, "安装没成: $e")
            result.success("安装没成，再试一次")
        }
    }

    @Suppress("DEPRECATION")
    private fun packageInfoOf(pm: PackageManager, path: String, installed: Boolean = false): PackageInfo? =
        try {
            val flags = if (Build.VERSION.SDK_INT >= 28) {
                PackageManager.GET_SIGNING_CERTIFICATES
            } else {
                PackageManager.GET_SIGNATURES
            }
            if (installed) {
                if (Build.VERSION.SDK_INT >= 33) {
                    pm.getPackageInfo(path, PackageManager.PackageInfoFlags.of(flags.toLong()))
                } else {
                    pm.getPackageInfo(path, flags)
                }
            } else {
                if (Build.VERSION.SDK_INT >= 33) {
                    pm.getPackageArchiveInfo(path, PackageManager.PackageInfoFlags.of(flags.toLong()))
                } else {
                    pm.getPackageArchiveInfo(path, flags)
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "读安装包信息没成: $e")
            null
        }

    @Suppress("DEPRECATION")
    private fun signaturesOf(info: PackageInfo?): Array<Signature>? {
        if (info == null) return null
        return if (Build.VERSION.SDK_INT >= 28) {
            info.signingInfo?.apkContentsSigners
        } else {
            info.signatures
        }
    }

    private fun sameSignature(a: PackageInfo, b: PackageInfo?): Boolean {
        val x = signaturesOf(a) ?: return false
        val y = signaturesOf(b) ?: return false
        if (x.isEmpty() || x.size != y.size) return false
        return x.indices.all { x[it] == y[it] }
    }

    private fun sha256(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        FileInputStream(file).use { input ->
            val buf = ByteArray(65536)
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                digest.update(buf, 0, n)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    companion object {
        private const val TAG = "FamLedgerUpdate"
        private const val CHANNEL = "com.famledger/update"
        private const val APK_TYPE = "application/vnd.android.package-archive"
    }
}
