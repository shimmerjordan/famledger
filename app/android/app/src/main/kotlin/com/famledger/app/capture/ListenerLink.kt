package com.famledger.app.capture

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.service.notification.NotificationListenerService
import android.util.Log

/**
 * 系统和监听服务之间的那条线：接着没有，断了怎么接回来。只在主线程上碰。
 *
 * 「通知使用权」开着不等于收得到通知：进程被系统（尤其是 MIUI）杀掉以后，开关还亮着，通知却一条也不来。
 */
object ListenerLink {
    /** 接着。 */
    const val ON = "on"

    /** 接着，可是没给「自启动」（见 [AutoStart]）：进程一没就断，系统也接不回来。 */
    const val FRAGILE = "fragile"

    /** 没授权，或者人自己关掉了。 */
    const val OFF = "off"

    /** 本来一直在记，授权被系统收走了（换过安装包、升级过系统）。 */
    const val STOPPED = "stopped"

    /** 授权开着，就是接不上。 */
    const val DISCONNECTED = "disconnected"

    private const val TAG = "FamLedgerLink"

    /** 进程刚起来时系统自己会来接，先等它这么久。 */
    private const val GRACE_MS = 3_000L

    /** 催过以后再等这么久，还没接上就是没接上。 */
    private const val RETRY_MS = 6_000L

    private val main = Handler(Looper.getMainLooper())
    private val waiting = ArrayList<(String) -> Unit>()
    private var connected = false

    fun onConnected() {
        connected = true
        settle(ON)
    }

    /** 回 false：本来就没接上。 */
    fun onDisconnected(): Boolean {
        val was = connected
        connected = false
        return was
    }

    /**
     * 现在是哪一种（上面五个之一）。授权开着、却没接着的，先等系统自己来接，等不到就催一次，有了结果才回。
     * App 回到前台时调一次，断了的就趁这时候接回来。
     */
    fun check(context: Context, onResult: (String) -> Unit = {}) {
        val app = context.applicationContext
        if (!CaptureListenerService.isEnabled(app)) {
            onResult(if (CapturePrefs.lastSeen(app) > 0) STOPPED else OFF)
            return
        }
        val tell = { state: String -> onResult(if (state == ON && AutoStart.isAllowed(app) == false) FRAGILE else state) }
        if (connected) {
            tell(ON)
            return
        }
        waiting.add(tell)
        if (waiting.size > 1) return // 已经在等了
        main.postDelayed({
            reconnect(app)
            main.postDelayed({ settle(DISCONNECTED) }, RETRY_MS)
        }, GRACE_MS)
    }

    private fun settle(state: String) {
        main.removeCallbacksAndMessages(null)
        val asked = waiting.toList()
        waiting.clear()
        for (tell in asked) tell(state)
    }

    private fun reconnect(app: Context) {
        Log.w(TAG, "listener is granted but not connected, reconnecting")
        val service = CaptureListenerService.componentName(app)
        // 系统只认「自己断开过、现在要接回来」的请求，别的一律不理（AOSP 的 ManagedServices.setComponentState）。
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            NotificationListenerService.requestUnbind(service)
        } else {
            // 老系统不让从外面断开，把服务停用再启用，系统会重新来接。安卓 15 起千万别这么做：
            // 系统一看服务停用了，就把人给的「通知使用权」收走（trimApprovedListsForInvalidServices）。
            val pm = app.packageManager
            for (state in listOf(PackageManager.COMPONENT_ENABLED_STATE_DISABLED, PackageManager.COMPONENT_ENABLED_STATE_DEFAULT)) {
                pm.setComponentEnabledSetting(service, state, PackageManager.DONT_KILL_APP)
            }
        }
        NotificationListenerService.requestRebind(service)
        // 还有一种：系统以为还接着，服务却没被拉起来。自己把它启动起来，系统手里那条线就通了。
        try {
            app.startService(Intent().setComponent(service))
        } catch (e: IllegalStateException) {
            Log.w(TAG, "not allowed to start the listener from the background", e)
        }
    }
}
