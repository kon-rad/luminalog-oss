package com.konradgnat.argo

import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.credentials.CredentialManager
import androidx.credentials.GetCredentialRequest
import androidx.credentials.exceptions.GetCredentialException
import com.google.android.libraries.identity.googleid.GetSignInWithGoogleOption
import com.google.android.libraries.identity.googleid.GoogleIdTokenCredential
import com.google.firebase.auth.GoogleAuthProvider
import com.google.firebase.auth.OAuthProvider
import kotlinx.coroutines.launch

@Composable
fun ProviderButtons(session: Session) {
    val activity = LocalActivity.current ?: return
    val scope = rememberCoroutineScope()
    val client = remember(activity) {
        val id = activity.resources.getIdentifier("default_web_client_id", "string", activity.packageName)
        if (id == 0) null else activity.getString(id)
    }
    var choosing by remember { mutableStateOf(false) }
    if (!session.configured) return
    OutlinedButton(onClick = {
        session.provider { service ->
            val provider = OAuthProvider.newBuilder("apple.com", service)
                .setScopes(listOf("email", "name")).build()
            service.startActivityForSignInWithProvider(activity, provider)
        }
    }, enabled = !choosing, modifier = Modifier.fillMaxWidth()) { Text("Sign in with Apple") }
    if (client != null) OutlinedButton(onClick = {
        choosing = true
        scope.launch {
            try {
                val request = GetCredentialRequest.Builder()
                    .addCredentialOption(GetSignInWithGoogleOption.Builder(client).build()).build()
                val data = CredentialManager.create(activity).getCredential(activity, request).credential.data
                val token = GoogleIdTokenCredential.createFrom(data).idToken
                session.provider { it.signInWithCredential(GoogleAuthProvider.getCredential(token, null)) }
            } catch (_: androidx.credentials.exceptions.NoCredentialException) {
                session.note = "No Google account is available. Add one or use email."
            } catch (_: GetCredentialException) {
                session.note = "Google sign-in did not finish. Try again."
            } catch (_: com.google.android.libraries.identity.googleid.GoogleIdTokenParsingException) {
                session.note = "Could not verify Google sign-in. Try again."
            } finally {
                choosing = false
            }
        }
    }, enabled = !choosing, modifier = Modifier.fillMaxWidth()) { Text("Continue with Google") }
}
