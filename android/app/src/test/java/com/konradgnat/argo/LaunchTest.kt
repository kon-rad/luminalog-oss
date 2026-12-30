package com.konradgnat.argo

import org.junit.Assert.*
import org.junit.Test

class LaunchTest {
    @Test fun firstAndSignedOut() {
        assertEquals(Screen.Landing, launch(false, null))
        assertEquals(Screen.Login, launch(true, null))
    }

    @Test fun restoreNeverImpliesUnlock() {
        assertEquals(Screen.Locked, launch(true, "a"))
        assertEquals(Screen.Locked, launch(true, "b", Access.Empty("a")))
        assertEquals(Screen.Locked, launch(true, "b", Access.Returning("a")))
        assertEquals(Screen.Login, launch(true, null, Access.Returning("a")))
    }

    @Test fun syntheticStates() {
        assertEquals(Screen.Home, launch(true, "a", Access.Empty("a")))
        assertEquals(Screen.Home, launch(true, "b", Access.Returning("b")))
        assertEquals(Screen.Locked, launch(true, "a", Access.Locked))
    }

    @Test fun storyLimit() {
        assertTrue(validAnswer(1, "  \n"))
        assertTrue(validAnswer(1, "好\n".repeat(750)))
        assertFalse(validAnswer(1, "word ".repeat(751)))
        assertEquals(18, questions.size)
    }
}
