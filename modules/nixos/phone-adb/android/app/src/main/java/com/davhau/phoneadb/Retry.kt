package com.davhau.phoneadb

/** How long to wait before the next attempt; awake: keep the CPU running until that attempt is over. */
data class Pause(val ms: Long, val awake: Boolean)

/**
 * When to try the server again. After a loss every few seconds, so that the phone is back right after a restart
 * of the server, but only as long as the allowance lasts: 5 minutes, earned again at a quarter of the time connected.
 * After that rarely, and a sleeping phone is not woken for it: the watchdog alarm is the clock then.
 */
class Retry {
    private var allowance = ALLOWANCE_MS
    private var slow = SLOW_FIRST_MS

    /** The connection was up for ms and is gone. */
    fun lost(ms: Long): Pause {
        allowance = (allowance + (ms - UNPAID_MS).coerceAtLeast(0) / 4).coerceAtMost(ALLOWANCE_MS)
        if (ms >= STABLE_MS) slow = SLOW_FIRST_MS
        return if (allowance > 0) fast(FIRST_MS) else slow()
    }

    /** An attempt of ms failed. Without a network only its return, which ends the wait early, is worth one. */
    fun failed(ms: Long, online: Boolean): Pause {
        if (!online) return Pause(SLOW_MAX_MS, false)
        // The rare attempts are free: a day's outage must not leave a debt for the next loss.
        if (allowance > 0) allowance -= ms.coerceAtMost(ATTEMPT_MS)
        return if (allowance > 0) fast((EVERY_MS - ms).coerceAtLeast(FIRST_MS)) else slow()
    }

    /** Another approved phone took over: back off instead of fighting it. */
    fun replaced(): Pause = slow()

    private fun fast(ms: Long): Pause {
        allowance -= ms
        return Pause(ms, true)
    }

    private fun slow(): Pause = Pause(slow, false).also { slow = (slow * 2).coerceAtMost(SLOW_MAX_MS) }

    companion object {
        const val FIRST_MS = 1_000L
        const val EVERY_MS = 3_000L
        const val ALLOWANCE_MS = 5 * 60_000L

        /** What one attempt is charged at most (Tunnel.kt); one that the phone slept through would cost it all. */
        const val ATTEMPT_MS = 20_000L

        /** A connection that breaks sooner earns nothing. */
        const val UNPAID_MS = 20_000L
        const val STABLE_MS = 10_000L
        const val SLOW_FIRST_MS = 30_000L
        const val SLOW_MAX_MS = 300_000L
    }
}
