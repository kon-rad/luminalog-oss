package com.konradgnat.argo

import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.*
import androidx.compose.ui.unit.dp
import androidx.lifecycle.viewmodel.compose.viewModel

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (!Environment.local) window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        enableEdgeToEdge()
        setContent {
            val colors = if (isSystemInDarkTheme()) darkColorScheme(
                primary = Color(0xFFE5A063), background = Color(0xFF16130E),
                surface = Color(0xFF221E17), onBackground = Color(0xFFF3EEE4),
                secondaryContainer = Color(0xFF3A2A1A)
            ) else lightColorScheme(
                primary = Color(0xFFA64F14), background = Color(0xFFF4F0E9),
                surface = Color(0xFFFBF8F3), onBackground = Color(0xFF2B2722),
                secondaryContainer = Color(0xFFF3E0D0)
            )
            MaterialTheme(colorScheme = colors) { JournalApp() }
        }
    }
}

@Composable
private fun JournalApp(session: Session = viewModel()) {
    Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
        Box(Modifier.safeDrawingPadding().imePadding(), contentAlignment = Alignment.Center) {
            key(session.uid) {
                if (session.busy) {
                    CircularProgressIndicator(Modifier.semantics { contentDescription = "Loading Argo" })
                } else if (session.screen == Screen.Home && !session.pending && session.step < 0) {
                    Tabs(session)
                } else {
                    key(session.step, session.screen) {
                        Column(Modifier.widthIn(max = 520.dp).fillMaxWidth()
                            .verticalScroll(rememberScrollState()).padding(24.dp),
                            verticalArrangement = Arrangement.spacedBy(16.dp)) {
                            Text("Argo", style = MaterialTheme.typography.titleLarge,
                                color = MaterialTheme.colorScheme.primary)
                            if (session.note.isNotBlank()) Text(session.note, Modifier.semantics {
                                liveRegion = LiveRegionMode.Polite
                            })
                            when {
                                session.pending && session.uid != null -> {
                                    Title("Keep this setup?")
                                    Text("Save your answers and choices for this account on this device only. Nothing will be published.")
                                    Primary("Save to this account") { session.advance(-1, session.soul) }
                                    TextButton(onClick = session::discard) { Text("Discard answers") }
                                    SignOut(session)
                                }
                                session.step >= 0 || session.screen == Screen.Landing -> Setup(session)
                                session.screen == Screen.Login -> Login(session)
                                else -> {
                                    Title("Your journal is locked")
                                    Text("Your account is signed in. A verified key is required to read this journal. Recovery is unavailable in this build.")
                                    Primary("Check vault again", session::retry)
                                    SignOut(session)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun Title(label: String) {
    Text(label, Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineLarge,
        fontFamily = FontFamily.Serif)
}

@Composable
private fun Primary(label: String, click: () -> Unit) {
    Button(onClick = click, modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp)) { Text(label) }
}

@Composable
private fun SignOut(session: Session) {
    TextButton(onClick = session::signOut) { Text("Sign out") }
}

@Composable
private fun Setup(session: Session) {
    val step = session.step
    val back = { session.advance(step - 1) }
    BackHandler(enabled = step >= 0, onBack = back)
    when (step) {
        -1 -> {
            Title("Your AI Journaling Companion.")
            Text("Talk, Write or Film Your Day.", style = MaterialTheme.typography.titleMedium)
            Card(colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surface)) {
                Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text("Make Argo Your Own", style = MaterialTheme.typography.titleMedium)
                    Text("You choose what your AI sees.")
                    Text("Your answers stay on this device. You can skip any question.")
                }
            }
            Primary("Get Started") { session.advance(0) }
            TextButton(onClick = session::loginPage) { Text("Sign in") }
        }
        questions.size -> {
            Title("Your journal & AI")
            Text("For hosted features, relevant entries, profile details and recordings are sent over an encrypted connection to AI providers. Your journal key stays on your device.")
            Text("Morpheus or Venice AI process summaries and prompts. Deepgram, Together AI or Venice AI transcribe recordings. Your chosen conversation provider receives relevant context and messages. Its privacy and retention terms apply.")
            Text("By continuing, you agree to this processing.")
            Primary("I Agree & Continue") { session.advance(step + 1) }
        }
        questions.size + 1 -> {
            Title("Your public Soul")
            Text("An ArgoSoul NFT on Base makes your first name, days journaled and lifetime word count public and permanent. Your entries and media stay private.")
            Text("This build saves your preference only. It cannot mint an NFT.")
            Primary("I understand & agree") { session.advance(-1, true) }
            TextButton(onClick = { session.advance(-1, false) }) { Text("Not now, keep my Soul private") }
        }
        else -> {
            Text("Question ${step + 1} of ${questions.size}")
            Title(questions[step])
            val value = session.answers[step]
            OutlinedTextField(value, { input ->
                if (validAnswer(step, input)) session.answers = session.answers.toMutableList().apply { set(step, input) }
            }, Modifier.fillMaxWidth(), minLines = if (step == 1) 5 else 1,
                label = { Text("Your answer (optional)") })
            if (step == 1) Text("${words(value)} / 750 words")
            Primary(if (step == questions.lastIndex) "Get started" else "Next") { session.advance(step + 1) }
        }
    }
    if (step >= 0) TextButton(onClick = back) { Text("Back") }
}

@Composable
private fun Login(session: Session) {
    var email by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    Title("Your journal, with a memory.")
    if (Environment.local) Text("Local test accounts only")
    ProviderButtons(session)
    OutlinedTextField(email, { email = it }, Modifier.fillMaxWidth(), singleLine = true,
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email), label = { Text("Email") })
    OutlinedTextField(password, { password = it }, Modifier.fillMaxWidth(), singleLine = true,
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
        visualTransformation = PasswordVisualTransformation(), label = { Text("Password") })
    Button(onClick = { session.authenticate(Action.Login, email, password) },
        enabled = email.isNotBlank() && password.isNotEmpty(), modifier = Modifier.fillMaxWidth()) { Text("Sign in") }
    OutlinedButton(onClick = { session.authenticate(Action.Create, email, password) },
        enabled = email.isNotBlank() && password.length >= 6, modifier = Modifier.fillMaxWidth()) { Text("Create account") }
    TextButton(onClick = { session.authenticate(Action.Reset, email, "") }, enabled = email.isNotBlank()) {
        Text("Forgot password?")
    }
}
