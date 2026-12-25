package com.famledger.app.capture

import android.app.Notification
import android.app.NotificationManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Process
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Log
import com.famledger.app.BuildConfig

/**
 * 通知监听：只做过滤与抽取，所有解析/分类都交给 headless Flutter 引擎里的 Dart 管线。
 *
 * 过滤顺序：自家包（调试构建放行 `capture_test` 渠道）→ 允许列表 → 常驻/前台服务通知 → 一个字都没有的。
 * 分组摘要不能跳过：微信常常只在折叠的那条里写多少钱。和单独的那条说的是同一笔，由 Dart 那边认。
 */
class CaptureListenerService : NotificationListenerService() {

    override fun onListenerConnected() {
        Log.i(TAG, "listener connected")
        ListenerLink.onConnected()
        catchUp()
        // 顺手把 headless 引擎和共享模型预热好，第一条支付通知就不用等引擎冷启动。
        HeadlessEngine.warmUp(applicationContext)
    }

    /** 服务停下时系统都会调一次，包括 [ListenerLink] 刚把它拉起来、系统却没来接的：那种不算断开，不然会没完没了地重连。 */
    override fun onListenerDisconnected() {
        if (!ListenerLink.onDisconnected()) return
        Log.i(TAG, "listener disconnected")
        if (isEnabled(this)) {
            requestRebind(componentName(this)) // 断开以后系统只许做这一件事；不管用的话 ListenerLink 还有别的办法
            ListenerLink.check(this)
        } else {
            CapturePrefs.forgetSeen(this) // 人自己关掉的：再打开时，关着的那段不补
        }
    }

    /** 只有 [ListenerLink] 会来「启动」它，为的是把它拉起来；系统接上以后不用一直算启动着。 */
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        stopSelf(startId)
        if (BuildConfig.DEBUG && intent?.action == E2eReceiver.ACTION_UNBIND) {
            requestUnbind()
            Process.killProcess(Process.myPid())
        }
        return START_NOT_STICKY
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null) return
        try {
            read(sbn)
        } catch (e: RuntimeException) {
            // 别的应用往通知里塞了读不出来的东西：跳过这一条，监听不能跟着崩。
            Log.w(TAG, "unreadable notification from ${sbn.packageName}", e)
        }
    }

    /**
     * 有的应用也读通知，读完还顺手收走（短信转发器转发完就收）。付款通知被它收走不算消失过：人没看过，付款的应用也不知道，
     * 再贴一遍还是原来那条。自家的结果通知被它收走，人就看不到「正确 / 修改 / 撤销」了，设置页要说一声。
     */
    override fun onNotificationRemoved(sbn: StatusBarNotification?, rankingMap: RankingMap?, reason: Int) {
        val taken = reason == REASON_LISTENER_CANCEL || reason == REASON_LISTENER_CANCEL_ALL
        if (sbn?.packageName == packageName) CapturePrefs.markResultsTaken(this, taken)
        if (!taken) super.onNotificationRemoved(sbn, rankingMap, reason) // 最后落到下面这个；安卓 8 以前系统直接调它
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        if (sbn != null && isWatched(sbn)) removed.add(sbn.key)
    }

    /** 断开的那段时间里弹出来、还挂在通知栏上的，补上。看过的 Dart 那边认得出来，不会记两遍。 */
    private fun catchUp() {
        val now = System.currentTimeMillis()
        val from = Notices.catchUpFrom(CapturePrefs.lastSeen(this), now)
        if (from == null) {
            CapturePrefs.start(this, now)
            return
        }
        val shown = try {
            activeNotifications.orEmpty()
        } catch (e: RuntimeException) {
            Log.w(TAG, "cannot read what is still in the shade", e)
            return
        }
        shown.filter { it.postTime > from }.sortedBy { it.postTime }.forEach(::onNotificationPosted)
    }

    private fun isWatched(sbn: StatusBarNotification): Boolean {
        if (sbn.packageName != packageName) return CapturePrefs.isAllowed(this, sbn.packageName)
        // 自家的结果通知绝不能再喂回管线；只有调试用的测试渠道例外。
        return BuildConfig.DEBUG && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            sbn.notification.channelId == ResultNotifier.TEST_CHANNEL
    }

    private fun read(sbn: StatusBarNotification) {
        val n = sbn.notification ?: return
        if (!isWatched(sbn)) return
        if (sbn.isOngoing || n.flags and Notification.FLAG_FOREGROUND_SERVICE != 0) return

        val extras = n.extras ?: return
        fun said(key: String) = extras.getCharSequence(key)?.toString()?.trim().orEmpty()
        val title = said(Notification.EXTRA_TITLE)
        val text = said(Notification.EXTRA_TEXT)
        val bigText = said(Notification.EXTRA_BIG_TEXT)
        val more = Notices.more(listOf(title, text, bigText), elsewhere(n))
        if (text.isEmpty() && bigText.isEmpty() && more.isEmpty()) return

        Log.i(TAG, "notification from ${sbn.packageName} (${text.length}+${bigText.length} chars, ${more.size} more)")
        HeadlessEngine.dispatchNotification(
            applicationContext,
            mapOf(
                "id" to sbn.key,
                "package" to sbn.packageName,
                "title" to title,
                "text" to text,
                "bigText" to bigText,
                "ticker" to n.tickerText?.toString()?.trim().orEmpty(),
                "more" to more,
                "postedAt" to sbn.postTime,
                "when" to n.`when`,
                "since" to CapturePrefs.startedAt(this),
                "summary" to (n.flags and Notification.FLAG_GROUP_SUMMARY != 0),
                "fresh" to removed.take(sbn.key),
            ),
        )
    }

    /** 标题、正文以外还写着字的地方：对话的最后一句、展开后的几行、角落里的小字、状态栏上滚过的那句。 */
    private fun elsewhere(n: Notification): List<CharSequence?> = buildList {
        @Suppress("DEPRECATION")
        val lastMessage = n.extras.getParcelableArray(Notification.EXTRA_MESSAGES)?.lastOrNull() as? Bundle
        add(lastMessage?.getCharSequence("text"))
        n.extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)?.let(::addAll)
        add(n.extras.getCharSequence(Notification.EXTRA_SUMMARY_TEXT))
        add(n.extras.getCharSequence(Notification.EXTRA_SUB_TEXT))
        add(n.tickerText)
    }

    companion object {
        private const val TAG = "FamLedgerListener"

        /**
         * 刚收走的那几条。不能记在服务自己身上：别的应用动一下自己的监听（短信转发器收一条就重启一次），
         * 系统就把所有监听都断开重接，服务换了一个，记着的就没了 —— 两分钟里坐两次地铁，第二次会当成刷新。
         */
        private val removed = RecentKeys()

        fun componentName(context: Context): ComponentName =
            ComponentName(context, CaptureListenerService::class.java)

        /** 用户是否已在「通知使用权」里放行了我们。 */
        fun isEnabled(context: Context): Boolean {
            val cn = componentName(context)
            // 直接问通知服务。写在设置里的那份要晚一会儿才改，人刚关掉就去读，读到的还是开着。
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                return context.getSystemService(NotificationManager::class.java).isNotificationListenerAccessGranted(cn)
            }
            val flat = Settings.Secure.getString(context.contentResolver, "enabled_notification_listeners").orEmpty()
            return flat.split(':').any { it == cn.flattenToString() || it == cn.flattenToShortString() }
        }
    }
}
