package com.famledger.app.capture

import android.app.AppOpsManager
import android.content.Context
import android.os.Build
import android.os.Process

/**
 * 小米（MIUI、澎湃）的「自启动」。没开的话，家账的进程一没（划掉后台、更新、系统清理、重启手机），系统想把监听接回来也会被拦下，
 * 自动记账就一直停着，直到人再打开家账。
 */
object AutoStart {
    /** MIUI 自己加的一项权限，公开的接口里没有。 */
    private const val OP_AUTO_START = 10008

    /** 开着没有；不是小米的手机、或者查不出来，回 null。 */
    fun isAllowed(context: Context): Boolean? {
        if (!Build.MANUFACTURER.equals("Xiaomi", ignoreCase = true)) return null
        val mode = try {
            AppOpsManager::class.java
                .getMethod("checkOpNoThrow", Int::class.java, Int::class.java, String::class.java)
                .invoke(context.getSystemService(AppOpsManager::class.java), OP_AUTO_START, Process.myUid(), context.packageName)
        } catch (e: ReflectiveOperationException) {
            null
        }
        return when (mode) {
            AppOpsManager.MODE_ALLOWED -> true
            AppOpsManager.MODE_IGNORED -> false
            else -> null
        }
    }
}
