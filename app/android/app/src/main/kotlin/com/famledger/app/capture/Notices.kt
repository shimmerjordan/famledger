package com.famledger.app.capture

/** 监听服务里不碰 Android API 的那几样，好单测。 */
object Notices {
    /**
     * 重新接上时最多往回补这么久。得比 Dart 那边「看过的记多久」（lib/capture/sightings.dart 的 kSightingsTtl，2 天）短：
     * 补回来的才认得出是看过的，不会再记一遍。
     */
    const val CATCH_UP_MS = 24 * 60 * 60 * 1000L

    private const val MAX_LINES = 8
    private const val MAX_CHARS = 500

    /** 通知上别处写的字：去掉空的、重复的、标题正文里已经有的。正文没写多少钱时，Dart 才看它们。 */
    fun more(said: List<String>, elsewhere: List<CharSequence?>): List<String> {
        val out = ArrayList<String>()
        for (raw in elsewhere) {
            val line = raw?.toString()?.trim()?.take(MAX_CHARS).orEmpty()
            if (line.isEmpty() || said.any { line in it } || out.any { line in it }) continue
            out.add(line)
            if (out.size == MAX_LINES) break
        }
        return out
    }

    /**
     * 重新接上时，补哪个时刻以后弹出来的：上次看过的那条之后，最多往回一天。
     * 从没看过（刚装好、刚授权）回 null，不补 —— 通知栏里挂着的是开始记账之前的事。
     */
    fun catchUpFrom(lastSeen: Long, now: Long): Long? = if (lastSeen <= 0) null else maxOf(lastSeen, now - CATCH_UP_MS)

    /** 又看过一条 [at] 弹出来的，「看到哪儿了」该记成多少。记的时刻还没到，是手机时间调乱过，按新的重来，不然以后再也不补了。 */
    fun nextSeen(lastSeen: Long, at: Long, now: Long): Long = if (lastSeen > now) at else maxOf(lastSeen, at)
}

/** 刚被收走的通知编号，只记最近 [max] 个。同一个编号收走以后又弹，是新的一条；没收走又弹，是刷新。 */
class RecentKeys(private val max: Int = 200) {
    private val keys = LinkedHashSet<String>()

    fun add(key: String) {
        keys.remove(key)
        keys.add(key)
        if (keys.size > max) keys.remove(keys.first())
    }

    /** 记着就拿掉，回 true。 */
    fun take(key: String): Boolean = keys.remove(key)
}
