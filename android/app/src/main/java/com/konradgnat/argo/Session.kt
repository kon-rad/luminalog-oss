package com.konradgnat.argo

import android.app.Application
import androidx.core.content.edit
import androidx.compose.runtime.*
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.google.firebase.auth.FirebaseAuth
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

enum class Action { Login, Create, Reset }

class Session(app: Application) : AndroidViewModel(app) {
    private val auth: FirebaseAuth? = Environment.auth(app)
    val configured get() = auth != null
    private val prefs = app.getSharedPreferences("launch", 0)
    private var completed = prefs.getBoolean("completed", false)
    var screen by mutableStateOf(launch(completed, null))
        private set
    var busy by mutableStateOf(auth != null)
    var note by mutableStateOf(if (auth == null) "Firebase configuration is missing." else "")
    var uid by mutableStateOf<String?>(null)
        private set
    var access by mutableStateOf<Access>(Access.Locked)
    var step by mutableIntStateOf(-1)
    var answers by mutableStateOf(List(questions.size) { "" })
    var soul by mutableStateOf<Boolean?>(null)
    var pending by mutableStateOf(false)
    private var epoch = 0
    private val listener = FirebaseAuth.AuthStateListener { source ->
        val user = source.currentUser
        if (uid != user?.uid) {
            val carry = uid == null && pending && user != null
            epoch++
            if (!carry) clearDraft()
            uid = user?.uid
            access = user?.let(Environment::access) ?: Access.Locked
            screen = launch(completed, uid, access)
            note = ""
            if (user != null) {
                completed = true
                prefs.edit { putBoolean("completed", true) }
                restore(user.uid)
            } else busy = false
        } else if (uid == null) busy = false
    }

    init { auth?.addAuthStateListener(listener) }
    override fun onCleared() { auth?.removeAuthStateListener(listener) }

    private fun clearDraft() {
        answers = List(questions.size) { "" }
        step = -1
        pending = false
        soul = null
    }

    private fun restore(owner: String) {
        val request = epoch
        busy = true
        viewModelScope.launch {
            val result = runCatching {
                withContext(Dispatchers.IO) { ProfileDraft(getApplication(), owner).read() }
            }
            if (request != epoch) return@launch
            busy = false
            result.onFailure {
                clearDraft()
                screen = Screen.Locked
                note = "Could not read your local setup. Retry or sign out."
            }.getOrNull()?.let { saved ->
                clearDraft()
                if (screen == Screen.Home) {
                    step = saved.getInt("step")
                    answers = List(questions.size) { saved.getJSONArray("answers").getString(it) }
                }
            }
        }
    }

    fun advance(next: Int, choice: Boolean? = null) {
        val owner = uid
        if (owner == null) {
            step = next
            if (choice != null) {
                soul = choice
                pending = true
                screen = Screen.Login
            }
            return
        }
        if (busy) return
        val request = epoch
        val values = answers
        busy = true
        viewModelScope.launch {
            val result = runCatching {
                withContext(Dispatchers.IO) { ProfileDraft(getApplication(), owner).save(next, values, choice) }
            }
            if (request != epoch) return@launch
            busy = false
            if (result.isFailure) {
                note = "Could not save setup. Try again."
            } else {
                note = ""
                step = next
                if (choice != null) {
                    clearDraft()
                    if (screen == Screen.Home) answers = values
                }
            }
        }
    }

    fun loginPage() { screen = Screen.Login }
    fun discard() = clearDraft()
    fun signOut() {
        clearDraft()
        access = Access.Locked
        screen = Screen.Login
        note = ""
        auth?.signOut()
    }

    fun retry() {
        val user = auth?.currentUser ?: return signOut()
        val request = epoch
        busy = true
        user.reload().addOnCompleteListener {
            if (request != epoch) return@addOnCompleteListener
            busy = false
            if (!it.isSuccessful) note = "Could not verify account. Retry or sign out."
            else {
                screen = launch(completed, user.uid, access)
                note = if (screen == Screen.Locked) "No verified journal key on this device." else ""
                restore(user.uid)
            }
        }
    }

    fun provider(start: (FirebaseAuth) -> com.google.android.gms.tasks.Task<com.google.firebase.auth.AuthResult>) {
        val service = auth ?: return
        if (busy || uid != null) return
        val request = epoch
        busy = true
        note = ""
        val task = runCatching { service.pendingAuthResult ?: start(service) }.getOrNull()
        fun failed() {
            if (request == epoch) {
                busy = false
                note = "Sign-in did not finish. Try again."
            }
        }
        if (task == null) failed() else task.addOnCompleteListener { if (!it.isSuccessful) failed() }
    }

    fun authenticate(action: Action, email: String, password: String) {
        val service = auth ?: return
        if (busy || uid != null) return
        val request = epoch
        note = ""
        busy = true
        val task = when (action) {
            Action.Login -> service.signInWithEmailAndPassword(email.trim(), password)
            Action.Create -> service.createUserWithEmailAndPassword(email.trim(), password)
            Action.Reset -> service.sendPasswordResetEmail(email.trim())
        }
        task.addOnCompleteListener {
            if (epoch != request) return@addOnCompleteListener
            if (!it.isSuccessful || action == Action.Reset) {
                busy = false
                note = if (it.isSuccessful) "Check your email for reset instructions."
                    else "Could not complete the request. Check your details and connection, then retry."
            }
        }
    }
}
