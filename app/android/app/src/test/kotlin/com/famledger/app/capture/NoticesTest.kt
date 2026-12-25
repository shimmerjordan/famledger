package com.famledger.app.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NoticesTest {
    private val hour = 60 * 60 * 1000L

    @Test
    fun `more keeps only what the title and body do not already say`() {
        assertEquals(
            listOf("微信支付: 已支付¥16.00", "[2条]微信支付: 已支付¥2.00"),
            Notices.more(
                listOf("微信支付", "已支付¥2.00", ""),
                listOf(null, "", "  ", "已支付¥2.00", "微信支付", " 微信支付: 已支付¥16.00 ", "微信支付: 已支付¥16.00", "[2条]微信支付: 已支付¥2.00"),
            ),
        )
        assertEquals(emptyList<String>(), Notices.more(listOf("标题", "正文"), listOf("标题", "正文", null)))
    }

    @Test
    fun `more is bounded`() {
        val many = (1..50).map { "第 $it 行" + "。".repeat(2000) }
        val kept = Notices.more(emptyList(), many)
        assertEquals(8, kept.size)
        assertTrue(kept.all { it.length <= 500 })
    }

    @Test
    fun `catches up from the last one seen, at most a day back, and never on the first connect`() {
        val now = 100 * hour
        assertNull(Notices.catchUpFrom(0L, now))
        assertEquals(98 * hour, Notices.catchUpFrom(98 * hour, now))
        assertEquals(76 * hour, Notices.catchUpFrom(1 * hour, now))
    }

    @Test
    fun `last seen only moves forward, unless the clock had been set to the future`() {
        assertEquals(20L, Notices.nextSeen(10L, 20L, now = 30L))
        assertEquals(20L, Notices.nextSeen(20L, 10L, now = 30L))
        assertEquals(25L, Notices.nextSeen(9_999L, 25L, now = 30L))
    }

    @Test
    fun `a key counts as re-posted once, and only recent ones are kept`() {
        val keys = RecentKeys(max = 2)
        assertFalse(keys.take("a"))
        keys.add("a")
        assertTrue(keys.take("a"))
        assertFalse(keys.take("a"))
        keys.add("a")
        keys.add("b")
        keys.add("a")
        keys.add("c")
        assertFalse(keys.take("b"))
        assertTrue(keys.take("a"))
        assertTrue(keys.take("c"))
    }
}
