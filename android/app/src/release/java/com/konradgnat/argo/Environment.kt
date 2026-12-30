package com.konradgnat.argo

import android.content.Context
import com.google.firebase.FirebaseApp
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.auth.FirebaseUser

object Environment {
    const val local = false
    fun auth(context: Context): FirebaseAuth? =
        FirebaseApp.initializeApp(context)?.let { FirebaseAuth.getInstance(it) }

    // Identity alone cannot establish a verified key and catalog.
    fun access(user: FirebaseUser): Access = Access.Locked
}
