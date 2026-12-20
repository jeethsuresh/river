package cool.gravitas.river

import org.junit.Assert.assertEquals
import org.junit.Test

class StorePushTest {
    @Test fun signOutCancelsQueuedRoomAlertBeforeAndroidListsIt() {
        val keys = setOf("pending:abc", "room:abc", "enabled:alice", "session")
        assertEquals(setOf("river:room:abc" to 1), StorePush.alertsToCancel(emptyList(), keys))
    }

    @Test fun cancellationIncludesExistingMessagesAndLeavesOngoingCallsAlone() {
        val active = listOf("river:room:abc" to 1, "river:older" to 2, null to 4201)
        val keys = setOf("pending:abc", "pending:def", "room:read")
        assertEquals(
            setOf("river:room:abc" to 1, "river:older" to 2, "river:room:def" to 1),
            StorePush.alertsToCancel(active, keys)
        )
    }
}
