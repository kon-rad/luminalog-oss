package com.konradgnat.argo

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp

@Composable
fun Tabs(session: Session) {
    var tab by remember { mutableStateOf("Home") }
    var selection by remember { mutableIntStateOf(0) }
    var composing by remember { mutableStateOf(false) }
    BackHandler(tab != "Home") { tab = "Home" }
    Scaffold(bottomBar = {
        NavigationBar(windowInsets = WindowInsets(0)) {
            listOf("Home", "Journal", "New entry", "Chats", "Menu").forEachIndexed { index, name ->
                if (index == 2) {
                    FilledIconButton(onClick = { composing = true },
                        modifier = Modifier.semantics { contentDescription = name }) { Text("+") }
                } else {
                    NavigationBarItem(selected = tab == name, onClick = { tab = name; selection++ },
                        icon = { Text(listOf("⌂", "▤", "", "◯", "☰")[index], Modifier.clearAndSetSemantics {}) },
                        label = { Text(name) })
                }
            }
        }
    }, contentWindowInsets = WindowInsets(0)) { padding ->
        key(selection, tab) {
            Column(Modifier.padding(padding).fillMaxSize().verticalScroll(rememberScrollState()).padding(24.dp),
                verticalArrangement = Arrangement.spacedBy(18.dp)) {
                Text(tab, Modifier.semantics { heading() }, style = MaterialTheme.typography.displaySmall,
                    fontFamily = FontFamily.Serif)
                when (tab) {
                    "Menu" -> {
                        OutlinedButton(onClick = { session.advance(0) }) { Text("About me") }
                        TextButton(onClick = session::signOut) { Text("Sign out") }
                    }
                    "Chats" -> Text("No conversations yet")
                    else -> {
                        if (session.access is Access.Returning) {
                            Card(Modifier.fillMaxWidth()) {
                                Text("A morning walk", Modifier.padding(20.dp), style = MaterialTheme.typography.titleLarge)
                                Text("The rain stopped just as I reached the park.", Modifier.padding(20.dp))
                            }
                        } else {
                            Text("No entries yet", style = MaterialTheme.typography.titleLarge)
                            Text("Your journal is waiting for its first page. Capture a thought, a moment, or a voice note.")
                        }
                        Button(onClick = { composing = true }) {
                            Text(if (session.access is Access.Empty && tab == "Home") "Write your first entry" else "New entry")
                        }
                    }
                }
                Text("Local test journal", style = MaterialTheme.typography.labelMedium)
            }
        }
    }
    if (composing) AlertDialog(onDismissRequest = { composing = false },
        title = { Text("New entry") },
        text = { Text("Entry capture requires a writable vault. This test journal is read-only.") },
        confirmButton = { TextButton(onClick = { composing = false }) { Text("Cancel") } })
}
