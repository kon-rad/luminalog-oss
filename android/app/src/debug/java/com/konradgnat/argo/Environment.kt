package com.konradgnat.argo

import android.content.Context
import com.google.firebase.FirebaseApp
import com.google.firebase.FirebaseOptions
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.auth.FirebaseUser

// Debug uses a named, local-only Firebase project even when release config exists.
object Environment {
    const val local = true
    fun auth(context: Context): FirebaseAuth {
        val app = FirebaseApp.getApps(context).firstOrNull { it.name == "sandbox" }
            ?: FirebaseApp.initializeApp(context, FirebaseOptions.Builder()
                .setApplicationId("1:123456789:android:123456789abc")
                .setProjectId("demo-argo-android")
                .setApiKey("demo-argo-android")
                .build(), "sandbox")
        return FirebaseAuth.getInstance(app).apply { useEmulator("127.0.0.1", 19099) }
    }
    fun access(user: FirebaseUser): Access = when (user.email) {
        "empty@example.test" -> Access.Empty(user.uid)
        "returning@example.test" -> Access.Returning(user.uid)
        else -> Access.Locked
    }
}

@androidx.compose.runtime.Composable
fun ProviderButtons(session: Session) = Unit
